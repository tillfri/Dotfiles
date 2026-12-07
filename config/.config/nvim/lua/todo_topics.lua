-- todo_topics.lua
-- Turns $TODO_NOTE into a topic index for $TODO_ROOT:
--   # Heading   ↔ $TODO_ROOT/<Heading>/
--   ## Heading  ↔ $TODO_ROOT/<Heading>/<Subheading>/
-- Every "- [ ]" line belongs to the heading it sits under (indented ones are subtasks).
--
-- Features
--   * virtual overview of open tasks above line 1 of the TODO file (extmark, not real text)
--   * :TodoTasks floating window (jump, toggle, filter, open dir / notes.md, create dirs)
--   * buffer-local <leader>oo / <leader>on in the TODO file (dir / notes.md of heading at cursor)
--
-- Heading overrides:  # Some Title <!-- dir: RealDirName -->   or   <!-- dir: none -->

local M = {}

M.config = {
  root = nil, -- $TODO_ROOT
  file = nil, -- $TODO_NOTE
  overview = true,
  tab_width = 4,
}

local ns = vim.api.nvim_create_namespace 'todo_topics'
local ns_float = vim.api.nvim_create_namespace 'todo_topics_float'

local ICON = { open = '󰄱 ', progress = '󰥔 ', done = '󰱒 ', dir = ' ', warn = '⚠ ', topic = '󰉋 ', sub = '󰉖 ' }

-- ── Helpers ──────────────────────────────────────────────────────────────────

local function trim(s)
  return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

--- Normalize a heading or directory name for matching.
--- "Asset 100 Design Team" == "Asset100-DesignTeam", umlauts in NFC and NFD (macOS) both → ae/oe/ue.
function M.normalize(s)
  s = s:gsub('([aouAOU])\204\136', '%1e') -- NFD: vowel + combining diaeresis
  s = s:gsub('ä', 'ae'):gsub('ö', 'oe'):gsub('ü', 'ue'):gsub('Ä', 'ae'):gsub('Ö', 'oe'):gsub('Ü', 'ue'):gsub('ß', 'ss')
  return (s:lower():gsub('[^%w]', ''))
end

local function norm_path(p)
  p = vim.fn.resolve(vim.fn.fnamemodify(p, ':p'))
  if vim.fn.has 'mac' == 1 then
    p = p:lower() -- APFS is case-insensitive (~/TODO == ~/todo)
  end
  return p
end

local function is_todo_buf(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return name ~= '' and M.config.file ~= nil and norm_path(name) == norm_path(M.config.file)
end

local function list_dirs(path)
  local out = {}
  if vim.fn.isdirectory(path) == 0 then
    return out
  end
  for name, type in vim.fs.dir(path) do
    if name:sub(1, 1) ~= '.' and (type == 'directory' or (type == 'link' and vim.fn.isdirectory(path .. '/' .. name) == 1)) then
      table.insert(out, name)
    end
  end
  table.sort(out)
  return out
end

local function today()
  return os.date '%Y-%m-%d'
end

-- ── Parser ───────────────────────────────────────────────────────────────────

local TASK_PAT = '^(%s*)[-*+] %[([ xX%-])%] (.*)$'

local function indent_width(ws)
  local w = 0
  for c in ws:gmatch '.' do
    w = w + (c == '\t' and M.config.tab_width or 1)
  end
  return w
end

local function status_of(ch)
  if ch == 'x' or ch == 'X' then
    return 'done'
  elseif ch == '-' then
    return 'progress'
  end
  return 'open'
end

--- Parse TODO.md lines.
--- Returns { sections = { {level, title, line, override, parent, tasks}, ... } }.
--- sections[1] is the implicit "Allgemein" section (level 0) for tasks before the first heading.
function M.parse(lines)
  local general = { level = 0, title = 'Allgemein', line = 0, tasks = {} }
  local sections = { general }
  local cur_top, cur = general, general
  local stack = {} -- open task chain for subtask nesting
  local in_fence = false

  for i, line in ipairs(lines) do
    if line:match '^%s*```' or line:match '^%s*~~~' then
      in_fence = not in_fence
      stack = {}
    elseif not in_fence then
      local hashes, rest = line:match '^(#+)%s+(.-)%s*$'
      if hashes and #hashes <= 2 then
        local override = rest:match '<!%-%-%s*dir:%s*(.-)%s*%-%->'
        local title = trim(rest:gsub('<!%-%-.-%-%->', ''))
        local sec = { level = #hashes, title = title, line = i, override = override, tasks = {} }
        if #hashes == 1 then
          cur_top = sec
        else
          sec.parent = cur_top.level == 1 and cur_top or nil
        end
        table.insert(sections, sec)
        cur = sec
        stack = {}
      elseif hashes then
        stack = {} -- ### and deeper: same section, but ends any task chain
      else
        local ws, mark, text = line:match(TASK_PAT)
        if ws then
          local task = {
            line = i,
            indent = indent_width(ws),
            status = status_of(mark),
            text = text,
            due = text:match 'due:(%d%d%d%d%-%d%d%-%d%d)',
            children = {},
            section = cur,
          }
          while #stack > 0 and stack[#stack].indent >= task.indent do
            table.remove(stack)
          end
          if #stack > 0 then
            task.parent = stack[#stack]
            table.insert(stack[#stack].children, task)
          else
            table.insert(cur.tasks, task)
          end
          table.insert(stack, task)
        elseif line:match '^%S' then
          stack = {} -- unindented paragraph text ends the task chain
        end
      end
    end
  end
  return { sections = sections }
end

-- ── Directory mapping ────────────────────────────────────────────────────────

--- Adds sec.dir_status ('ok' | 'missing' | 'none') and sec.dir (path, also the suggested one when missing).
--- Returns the list of orphan dirs: { {name, path, level, parent_section} }.
function M.resolve(parsed)
  local root = M.config.root
  local orphans = {}

  local function match(base, sec)
    if sec.override then
      local p = base .. '/' .. sec.override
      return vim.fn.isdirectory(p) == 1, p
    end
    local key = M.normalize(sec.title)
    for _, name in ipairs(list_dirs(base)) do
      if M.normalize(name) == key then
        return true, base .. '/' .. name
      end
    end
    return false, base .. '/' .. sec.title:gsub('/', '-')
  end

  local claimed = {} -- path → true
  for _, sec in ipairs(parsed.sections) do
    if sec.level == 0 then
      sec.dir_status = 'none'
    elseif sec.override == 'none' or (sec.parent and sec.parent.dir_status == 'none') then
      sec.dir_status = 'none'
    else
      local base = root
      if sec.level == 2 and sec.parent then
        base = sec.parent.dir
      end
      local ok, path = match(base, sec)
      if sec.level == 2 and sec.parent and sec.parent.dir_status ~= 'ok' then
        ok = false
      end
      sec.dir_status = ok and 'ok' or 'missing'
      sec.dir = path
      if ok then
        claimed[norm_path(path)] = true
      end
    end
  end

  local function collect(base, level, parent_sec)
    for _, name in ipairs(list_dirs(base)) do
      local p = base .. '/' .. name
      if not claimed[norm_path(p)] then
        table.insert(orphans, { name = name, path = p, level = level, parent = parent_sec })
      end
    end
  end
  collect(root, 1, nil)
  for _, sec in ipairs(parsed.sections) do
    if sec.level == 1 and sec.dir_status == 'ok' then
      collect(sec.dir, 2, sec)
    end
  end
  return orphans
end

local function count(tasks)
  local open, total = 0, 0
  for _, t in ipairs(tasks) do
    total = total + 1
    if t.status ~= 'done' then
      open = open + 1
    end
    local o, n = count(t.children)
    open, total = open + o, total + n
  end
  return open, total
end

local function section_label(sec)
  if sec.level == 2 and sec.parent then
    return sec.parent.title .. ' › ' .. sec.title
  end
  return sec.title
end

local function due_chunk(task)
  if not task.due then
    return nil
  end
  local t = today()
  if task.due < t then
    return { '  ' .. task.due .. ' überfällig', 'TodoTopicsOverdue' }
  elseif task.due == t then
    return { '  ' .. task.due .. ' heute', 'TodoTopicsToday' }
  end
  return { '  ' .. task.due, 'TodoTopicsDue' }
end

local function task_text(task)
  return (task.text:gsub('%s*due:%d%d%d%d%-%d%d%-%d%d', ''))
end

local function status_icon(task)
  if task.status == 'done' then
    return ICON.done, 'TodoTopicsDone'
  elseif task.status == 'progress' then
    return ICON.progress, 'TodoTopicsProgress'
  end
  return ICON.open, 'TodoTopicsOpen'
end

--- A task is shown if it matches the filter itself or has a shown descendant.
local function visible(task, show_done)
  if show_done or task.status ~= 'done' then
    return true
  end
  for _, c in ipairs(task.children) do
    if visible(c, show_done) then
      return true
    end
  end
  return false
end

local function load_state(buf)
  local parsed = M.parse(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  local orphans = M.resolve(parsed)
  return parsed, orphans
end

-- ── Virtual overview ─────────────────────────────────────────────────────────

local enabled = {} -- buf → bool

function M.render_overview(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.b[buf].todo_topics_height = 0
  if enabled[buf] == false or not M.config.overview or vim.api.nvim_buf_line_count(buf) == 0 then
    return
  end

  local parsed = load_state(buf)
  local vl = {}
  local n_open, n_overdue = 0, 0
  local t = today()

  local function walk(tasks, depth)
    for _, task in ipairs(tasks) do
      if visible(task, false) then
        local icon, hl = status_icon(task)
        local chunks = { { string.rep('  ', depth + 2), 'Normal' }, { icon, hl } }
        table.insert(chunks, { task_text(task), task.status == 'done' and 'TodoTopicsDone' or 'Normal' })
        local d = due_chunk(task)
        if d then
          table.insert(chunks, d)
        end
        table.insert(vl, chunks)
        walk(task.children, depth + 1)
      end
    end
  end

  for _, sec in ipairs(parsed.sections) do
    local open, total = count(sec.tasks)
    if open > 0 then
      n_open = n_open + open
      local head = { { '  ' .. section_label(sec), 'TodoTopicsTopic' }, { ('  [%d/%d]'):format(open, total), 'TodoTopicsDim' } }
      if sec.dir_status == 'missing' then
        table.insert(head, { '  ' .. ICON.warn .. 'kein Ordner', 'TodoTopicsWarn' })
      end
      table.insert(vl, head)
      walk(sec.tasks, 0)
    end
  end

  local function overdue(tasks)
    for _, task in ipairs(tasks) do
      if task.status ~= 'done' and task.due and task.due < t then
        n_overdue = n_overdue + 1
      end
      overdue(task.children)
    end
  end
  for _, sec in ipairs(parsed.sections) do
    overdue(sec.tasks)
  end

  local header = { { ' 󰄲 Aufgaben', 'TodoTopicsHeader' }, { ('  ·  %d offen'):format(n_open), 'TodoTopicsDim' } }
  if n_overdue > 0 then
    table.insert(header, { ('  ·  %d überfällig'):format(n_overdue), 'TodoTopicsOverdue' })
  end
  table.insert(header, { '   (<leader>ol für Details)', 'TodoTopicsDim' })
  table.insert(vl, 1, header)
  if n_open == 0 then
    table.insert(vl, { { '  Keine offenen Aufgaben', 'TodoTopicsDim' } })
  end
  table.insert(vl, { { string.rep('─', 60), 'TodoTopicsDim' } })

  vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_lines = vl, virt_lines_above = true })
  vim.b[buf].todo_topics_height = #vl
end

--- virt_lines above line 1 are only visible with topfill > 0.
local function reveal_overview(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    vim.api.nvim_win_call(win, function()
      vim.fn.line 'w0' -- apply a pending scroll, so topline is current after a jump like gg
      local view = vim.fn.winsaveview()
      if view.topline == 1 then
        view.topfill = vim.b[buf].todo_topics_height or 0
        vim.fn.winrestview(view)
      end
    end)
  end
end

function M.toggle_overview(arg)
  local buf = vim.api.nvim_get_current_buf()
  if not is_todo_buf(buf) then
    vim.notify('TodoOverview: nur in ' .. M.config.file, vim.log.levels.WARN)
    return
  end
  if arg == 'on' then
    enabled[buf] = true
  elseif arg == 'off' then
    enabled[buf] = false
  else
    enabled[buf] = enabled[buf] == false
  end
  M.render_overview(buf)
  reveal_overview(buf)
end

-- ── Shared actions ───────────────────────────────────────────────────────────

local function todo_buf()
  local file = M.config.file
  if vim.fn.filereadable(file) == 0 then
    vim.notify('todo_topics: ' .. file .. ' existiert nicht', vim.log.levels.ERROR)
    return nil
  end
  local buf = vim.fn.bufadd(file)
  vim.fn.bufload(buf)
  return buf
end

--- Write the TODO buffer if no window shows it (otherwise leave it like a normal edit).
local function autosave(buf)
  if #vim.fn.win_findbuf(buf) == 0 then
    vim.api.nvim_buf_call(buf, function()
      vim.cmd 'silent write'
    end)
  end
  M.render_overview(buf)
end

local function set_status(buf, lnum, new)
  local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1]
  if not line or not line:match(TASK_PAT) then
    vim.notify('todo_topics: Zeile ' .. lnum .. ' ist keine Aufgabe mehr', vim.log.levels.WARN)
    return
  end
  local ws, rest = line:match '^(%s*[-*+] )%[[ xX%-]%](.*)$'
  vim.api.nvim_buf_set_lines(buf, lnum - 1, lnum, false, { ws .. '[' .. new .. ']' .. rest })
  autosave(buf)
end

--- Most specific existing dirs for a section: sub dir, then topic dir.
local function dirs_for(sec)
  local out = {}
  local s = sec
  while s do
    if s.dir_status == 'ok' then
      table.insert(out, s.dir)
    end
    s = s.parent
  end
  return out
end

local function open_dir(dir)
  local ok, yazi = pcall(require, 'yazi')
  if ok then
    yazi.yazi(nil, dir)
  else
    vim.cmd.edit(vim.fn.fnameescape(dir))
  end
end

local function open_section_dir(sec)
  local dirs = dirs_for(sec)
  if #dirs == 0 then
    vim.notify(('„%s“ hat keinen Ordner (im Task-Fenster mit a anlegen)'):format(sec.title), vim.log.levels.WARN)
    return
  end
  open_dir(dirs[1])
end

local function open_section_notes(sec)
  local dirs = dirs_for(sec)
  if #dirs == 0 then
    vim.notify(('„%s“ hat keinen Ordner (im Task-Fenster mit a anlegen)'):format(sec.title), vim.log.levels.WARN)
    return
  end
  for _, d in ipairs(dirs) do
    if vim.fn.filereadable(d .. '/notes.md') == 1 then
      vim.cmd.edit(vim.fn.fnameescape(d .. '/notes.md'))
      return
    end
  end
  vim.cmd.edit(vim.fn.fnameescape(dirs[1] .. '/notes.md')) -- new file, created on :w
end

--- Create the missing dir of a section; add a <!-- dir: --> override if the chosen name would not match.
local function create_section_dir(buf, sec, done_cb)
  if sec.dir_status ~= 'missing' then
    vim.notify(('„%s“: %s'):format(sec.title, sec.dir_status == 'ok' and 'Ordner existiert bereits' or 'ohne Ordner markiert'), vim.log.levels.INFO)
    return
  end
  if sec.level == 2 and (not sec.parent or sec.parent.dir_status ~= 'ok') then
    vim.notify('Zuerst den Ordner des Oberthemas anlegen', vim.log.levels.WARN)
    return
  end
  local base = sec.level == 2 and sec.parent.dir or M.config.root
  vim.ui.input({ prompt = 'Ordner in ' .. vim.fn.fnamemodify(base, ':~') .. '/: ', default = sec.title:gsub('/', '-') }, function(name)
    if not name or trim(name) == '' then
      return
    end
    name = trim(name)
    vim.fn.mkdir(base .. '/' .. name, 'p')
    if M.normalize(name) ~= M.normalize(sec.title) then
      local line = vim.api.nvim_buf_get_lines(buf, sec.line - 1, sec.line, false)[1]
      line = line:gsub('%s*<!%-%-%s*dir:.-%-%->', '')
      vim.api.nvim_buf_set_lines(buf, sec.line - 1, sec.line, false, { line .. ' <!-- dir: ' .. name .. ' -->' })
      autosave(buf)
    end
    vim.notify('Angelegt: ' .. vim.fn.fnamemodify(base .. '/' .. name, ':~'))
    if done_cb then
      done_cb()
    end
  end)
end

--- Insert a heading for an orphan dir: # at EOF, ## at the end of its parent section.
local function add_heading(buf, parsed, orphan)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local at = #lines
  local text = { '', (orphan.level == 1 and '# ' or '## ') .. orphan.name, '' }
  if orphan.level == 2 then
    for _, sec in ipairs(parsed.sections) do
      if sec.level == 1 and sec.line > orphan.parent.line then
        at = sec.line - 1
        break
      end
    end
    while at > 0 and lines[at]:match '^%s*$' do
      at = at - 1
    end
  end
  vim.api.nvim_buf_set_lines(buf, at, at, false, text)
  autosave(buf)
  return at + 2
end

-- ── Floating task window ─────────────────────────────────────────────────────

local float = { win = nil, buf = nil, src = nil, show_done = false, items = {}, prev_win = nil }

local function close_float()
  if float.win and vim.api.nvim_win_is_valid(float.win) then
    vim.api.nvim_win_close(float.win, true)
  end
  float.win, float.buf = nil, nil
end

local function float_item()
  if not (float.win and vim.api.nvim_win_is_valid(float.win)) then
    return nil
  end
  return float.items[vim.api.nvim_win_get_cursor(float.win)[1]]
end

local function build_float()
  local parsed, orphans = load_state(float.src)
  local lines, hls, items = {}, {}, {}

  local function add(chunks, item)
    local text, col = '', 0
    local row = #lines
    for _, c in ipairs(chunks) do
      text = text .. c[1]
      if c[2] then
        table.insert(hls, { row, col, col + #c[1], c[2] })
      end
      col = col + #c[1]
    end
    table.insert(lines, text)
    items[#lines] = item
  end

  local function dir_chunk(sec)
    if sec.dir_status == 'ok' then
      return { '  ' .. ICON.dir .. vim.fn.fnamemodify(sec.dir, ':~'), 'TodoTopicsDim' }
    elseif sec.dir_status == 'missing' then
      return { '  ' .. ICON.warn .. 'kein Ordner', 'TodoTopicsWarn' }
    end
    return { '', nil }
  end

  local function walk(tasks, depth)
    for _, task in ipairs(tasks) do
      if visible(task, float.show_done) then
        local icon, hl = status_icon(task)
        local chunks = { { string.rep('  ', depth + 2) }, { icon, hl }, { task_text(task), task.status == 'done' and 'TodoTopicsDone' or nil } }
        local d = due_chunk(task)
        if d then
          table.insert(chunks, d)
        end
        add(chunks, { kind = 'task', task = task, section = task.section })
        walk(task.children, depth + 1)
      end
    end
  end

  local n_open = 0
  for _, sec in ipairs(parsed.sections) do
    local open, total = count(sec.tasks)
    n_open = n_open + open
    local hidden = (sec.dir_status == 'none' and total == 0) -- e.g. "Allgemein" or <!-- dir: none --> without tasks
    if not hidden then
      if sec.level == 1 then
        add({ { '' } }, nil)
      end
      local indent = sec.level == 2 and '  ' or ''
      local icon = sec.level == 2 and ICON.sub or ICON.topic
      add({
        { indent .. icon .. sec.title, sec.level == 2 and 'TodoTopicsSub' or 'TodoTopicsTopic' },
        { total > 0 and ('  [%d/%d]'):format(open, total) or '', 'TodoTopicsDim' },
        dir_chunk(sec),
      }, { kind = 'section', section = sec })
      walk(sec.tasks, sec.level == 2 and 1 or 0)
    end
  end

  if #orphans > 0 then
    add({ { '' } }, nil)
    add({ { ICON.warn .. 'Ordner ohne Heading', 'TodoTopicsWarn' } }, nil)
    for _, o in ipairs(orphans) do
      local label = o.level == 2 and (o.parent.title .. ' / ' .. o.name) or o.name
      add({ { '  ' .. ICON.dir .. label, 'TodoTopicsDim' } }, { kind = 'orphan', orphan = o })
    end
  end

  table.insert(lines, 1, '')
  local header = (' 󰄲 %d offen   ·   erledigte: %s'):format(n_open, float.show_done and 'sichtbar' or 'versteckt')
  lines[1] = header
  local shifted_items, shifted_hls = {}, { { 0, 0, #header, 'TodoTopicsHeader' } }
  for k, v in pairs(items) do
    shifted_items[k + 1] = v
  end
  for _, h in ipairs(hls) do
    table.insert(shifted_hls, { h[1] + 1, h[2], h[3], h[4] })
  end
  return lines, shifted_hls, shifted_items, parsed
end

local function item_key(it)
  if it.kind == 'task' then
    return 'task:' .. section_label(it.section) .. ':' .. it.task.text
  elseif it.kind == 'section' then
    return 'section:' .. it.section.title
  end
  return 'orphan:' .. it.orphan.path
end

local function render_float(keep)
  if not (float.buf and vim.api.nvim_buf_is_valid(float.buf)) then
    return
  end
  local lines, hls, items, parsed = build_float()
  float.items, float.parsed = items, parsed
  vim.bo[float.buf].modifiable = true
  vim.api.nvim_buf_set_lines(float.buf, 0, -1, false, lines)
  vim.bo[float.buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(float.buf, ns_float, 0, -1)
  for _, h in ipairs(hls) do
    vim.api.nvim_buf_set_extmark(float.buf, ns_float, h[1], h[2], { end_col = h[3], hl_group = h[4] })
  end

  -- restore cursor: same item (by text, closest to old row; source lines may shift after
  -- format-on-save), else same position, else first task
  local target
  if keep then
    local best
    for lnum, it in pairs(items) do
      if it.kind == keep.kind and item_key(it) == keep.key then
        local dist = math.abs(lnum - (keep.row or lnum))
        if not best or dist < best then
          best, target = dist, lnum
        end
      end
    end
  end
  if not target and keep and keep.row then
    -- item vanished (e.g. checked + hidden): stay at the same position, next task from there
    for lnum = math.min(keep.row, #lines), #lines do
      if items[lnum] and items[lnum].kind == 'task' then
        target = lnum
        break
      end
    end
    target = target or math.min(keep.row, #lines)
  end
  if not target then
    for lnum = 1, #lines do
      if items[lnum] and items[lnum].kind == 'task' then
        target = lnum
        break
      end
    end
  end
  pcall(vim.api.nvim_win_set_cursor, float.win, { target or 1, 0 })
end

local function keep_ref()
  local it = float_item()
  if not it then
    return nil
  end
  return {
    kind = it.kind,
    key = item_key(it),
    row = vim.api.nvim_win_get_cursor(float.win)[1],
  }
end

local function jump_to(lnum)
  local src = float.src
  close_float()
  local wins = vim.fn.win_findbuf(src)
  local tab_wins = vim.api.nvim_tabpage_list_wins(0)
  local target
  for _, w in ipairs(wins) do
    if vim.tbl_contains(tab_wins, w) then
      target = w
      break
    end
  end
  if target then
    vim.api.nvim_set_current_win(target)
  else
    if float.prev_win and vim.api.nvim_win_is_valid(float.prev_win) then
      vim.api.nvim_set_current_win(float.prev_win)
    end
    vim.cmd.buffer(src)
  end
  vim.api.nvim_win_set_cursor(0, { math.max(lnum, 1), 0 })
  vim.cmd 'normal! zvzz'
end

local actions = {}

function actions.jump()
  local it = float_item()
  if not it then
    return
  end
  if it.kind == 'task' then
    jump_to(it.task.line)
  elseif it.kind == 'section' then
    jump_to(it.section.line)
  elseif it.kind == 'orphan' then
    close_float()
    open_dir(it.orphan.path)
  end
end

local function toggle_with(fn)
  return function()
    local it = float_item()
    if not it or it.kind ~= 'task' then
      return
    end
    local keep = keep_ref()
    set_status(float.src, it.task.line, fn(it.task.status))
    render_float(keep)
  end
end

actions.toggle = toggle_with(function(s)
  return s == 'done' and ' ' or 'x'
end)

actions.progress = toggle_with(function(s)
  return s == 'progress' and ' ' or '-'
end)

function actions.filter()
  float.show_done = not float.show_done
  render_float(keep_ref())
end

function actions.dir()
  local it = float_item()
  if not it then
    return
  end
  if it.kind == 'orphan' then
    close_float()
    open_dir(it.orphan.path)
  elseif it.section then
    if #dirs_for(it.section) > 0 then
      close_float()
    end
    open_section_dir(it.section)
  end
end

function actions.notes()
  local it = float_item()
  if not it then
    return
  end
  local sec = it.section
  if it.kind == 'orphan' then
    close_float()
    vim.cmd.edit(vim.fn.fnameescape(it.orphan.path .. '/notes.md'))
  elseif sec then
    if #dirs_for(sec) > 0 then
      if float.prev_win and vim.api.nvim_win_is_valid(float.prev_win) then
        close_float()
        vim.api.nvim_set_current_win(float.prev_win)
      else
        close_float()
      end
    end
    open_section_notes(sec)
  end
end

function actions.add()
  local it = float_item()
  if not it then
    return
  end
  if it.kind == 'orphan' then
    add_heading(float.src, float.parsed, it.orphan)
    render_float { kind = 'section', key = 'section:' .. it.orphan.name }
  elseif it.section then
    local keep = keep_ref()
    create_section_dir(float.src, it.section, function()
      render_float(keep)
    end)
  end
end

function M.open_tasks()
  local src = todo_buf()
  if not src then
    return
  end
  if float.win and vim.api.nvim_win_is_valid(float.win) then
    vim.api.nvim_set_current_win(float.win)
    return
  end
  float.src = src
  float.prev_win = vim.api.nvim_get_current_win()
  float.buf = vim.api.nvim_create_buf(false, true)
  vim.bo[float.buf].bufhidden = 'wipe'
  vim.bo[float.buf].filetype = 'todo_topics'

  local width = math.min(110, vim.o.columns - 8)
  local height = math.max(10, vim.o.lines - 8)
  float.win = vim.api.nvim_open_win(float.buf, true, {
    relative = 'editor',
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    style = 'minimal',
    border = 'rounded',
    title = ' TODO ',
    title_pos = 'center',
    footer = ' <CR> springen  x abhaken  - in Arbeit  d erledigte  o Ordner  n notes  a anlegen  q schließen ',
    footer_pos = 'center',
  })
  vim.wo[float.win].cursorline = true
  vim.wo[float.win].wrap = false

  render_float()

  local function map(lhs, fn)
    vim.keymap.set('n', lhs, fn, { buffer = float.buf, nowait = true, silent = true })
  end
  map('<CR>', actions.jump)
  map('x', actions.toggle)
  map('-', actions.progress)
  map('d', actions.filter)
  map('o', actions.dir)
  map('n', actions.notes)
  map('a', actions.add)
  map('r', function()
    render_float(keep_ref())
  end)
  map('q', close_float)
  map('<Esc>', close_float)

  vim.api.nvim_create_autocmd('WinLeave', {
    buffer = float.buf,
    once = true,
    callback = function()
      -- defer: vim.ui.input (a) briefly leaves the window; only close if focus really moved elsewhere
      vim.defer_fn(function()
        if float.win and vim.api.nvim_win_is_valid(float.win) and vim.api.nvim_get_current_win() ~= float.win then
          local cur = vim.api.nvim_get_current_win()
          local cfg = vim.api.nvim_win_get_config(cur)
          if cfg.relative == '' then
            close_float()
          end
        end
      end, 50)
    end,
  })
end

-- ── Buffer integration ───────────────────────────────────────────────────────

local function section_at_cursor(buf)
  local parsed = load_state(buf)
  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local found = parsed.sections[1]
  for _, sec in ipairs(parsed.sections) do
    if sec.line <= lnum then
      found = sec
    end
  end
  return found
end

local timers = {}

local function attach(buf)
  if vim.b[buf].todo_topics_attached then
    return
  end
  vim.b[buf].todo_topics_attached = true

  vim.keymap.set('n', '<leader>oo', function()
    open_section_dir(section_at_cursor(buf))
  end, { buffer = buf, desc = 'Todo: Ordner des Themas öffnen' })
  vim.keymap.set('n', '<leader>on', function()
    open_section_notes(section_at_cursor(buf))
  end, { buffer = buf, desc = 'Todo: notes.md des Themas öffnen' })

  local group = vim.api.nvim_create_augroup('todo_topics_buf_' .. buf, { clear = true })
  -- jumps like gg reset topfill to 0, which hides the overview again
  vim.api.nvim_create_autocmd('CursorMoved', {
    group = group,
    buffer = buf,
    callback = function()
      if vim.api.nvim_win_get_cursor(0)[1] == 1 then
        reveal_overview(buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
    group = group,
    buffer = buf,
    callback = function()
      timers[buf] = timers[buf] or vim.uv.new_timer()
      timers[buf]:stop()
      timers[buf]:start(300, 0, vim.schedule_wrap(function()
        M.render_overview(buf)
      end))
    end,
  })
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = group,
    buffer = buf,
    callback = function()
      M.render_overview(buf)
    end,
  })
  vim.api.nvim_create_autocmd('BufWipeout', {
    group = group,
    buffer = buf,
    callback = function()
      if timers[buf] then
        timers[buf]:stop()
        timers[buf]:close()
        timers[buf] = nil
      end
      enabled[buf] = nil
    end,
  })
end

-- ── Setup ────────────────────────────────────────────────────────────────────

local function set_highlights()
  local links = {
    TodoTopicsHeader = 'Title',
    TodoTopicsTopic = 'Function',
    TodoTopicsSub = 'Identifier',
    TodoTopicsDim = 'Comment',
    TodoTopicsWarn = 'DiagnosticWarn',
    TodoTopicsOverdue = 'DiagnosticError',
    TodoTopicsToday = 'DiagnosticWarn',
    TodoTopicsDue = 'DiagnosticHint',
    TodoTopicsOpen = 'RenderMarkdownUnchecked',
    TodoTopicsProgress = 'RenderMarkdownTodo',
    TodoTopicsDone = 'Comment',
  }
  for name, target in pairs(links) do
    vim.api.nvim_set_hl(0, name, { link = target, default = true })
  end
end

function M.setup(opts)
  M.config = vim.tbl_extend('force', M.config, opts or {})
  M.config.root = vim.fn.expand(M.config.root or vim.env.TODO_ROOT or '~/todo')
  M.config.file = vim.fn.expand(M.config.file or vim.env.TODO_NOTE or (M.config.root .. '/TODO.md'))
  set_highlights()

  local group = vim.api.nvim_create_augroup('todo_topics', { clear = true })
  vim.api.nvim_create_autocmd('ColorScheme', { group = group, callback = set_highlights })
  vim.api.nvim_create_autocmd('BufEnter', {
    group = group,
    pattern = '*.md',
    callback = function(args)
      if is_todo_buf(args.buf) then
        attach(args.buf)
        M.render_overview(args.buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufWinEnter', {
    group = group,
    pattern = '*.md',
    callback = function(args)
      if is_todo_buf(args.buf) then
        attach(args.buf)
        M.render_overview(args.buf)
        reveal_overview(args.buf)
      end
    end,
  })

  vim.api.nvim_create_user_command('TodoTasks', M.open_tasks, { desc = 'Aufgaben aus $TODO_NOTE im Float' })
  vim.api.nvim_create_user_command('TodoOverview', function(a)
    M.toggle_overview(a.args)
  end, { nargs = '?', complete = function()
    return { 'toggle', 'on', 'off' }
  end, desc = 'Virtuelle Aufgaben-Übersicht in $TODO_NOTE' })

  -- the file may already be open (lazy-loading after VimEnter)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and is_todo_buf(buf) then
      attach(buf)
      M.render_overview(buf)
    end
  end
end

return M
