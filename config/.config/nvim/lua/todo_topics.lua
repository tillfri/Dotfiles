-- todo_topics.lua
-- Inbox + one TODO.md per folder:
--   $TODO_NOTE                      inbox (time tracking, scratchpad, new tasks)
--   $TODO_ROOT/<Topic>/TODO.md
--   $TODO_ROOT/<Topic>/<Sub>/TODO.md
-- Every "- [ ]" line is a task (indented ones are subtasks). Tasks in the inbox are
-- "not sorted yet" and get moved into a folder's TODO.md.
--
-- Features
--   * virtual overview above line 1 of the inbox (extmark, not real text):
--     inbox tasks in red, below that the number of open tasks per folder
--   * :TodoTasks floating window (jump, toggle, move, filter, open dir / notes.md)
--   * buffer-local <leader>om in any of these TODO.md files: move the task at the cursor

local M = {}

M.config = {
  root = nil, -- $TODO_ROOT
  file = nil, -- $TODO_NOTE
  overview = true,
  tab_width = 4,
}

local ns = vim.api.nvim_create_namespace 'todo_topics'
local ns_float = vim.api.nvim_create_namespace 'todo_topics_float'

local ICON = { open = '󰄱 ', progress = '󰥔 ', done = '󰱒 ', inbox = '󰚇 ', topic = '󰉋 ', sub = '󰉖 ' }

local MAX_DEPTH = 2 -- <Topic>/<Sub>
local TODO_NAME = 'TODO.md'

-- ── Helpers ──────────────────────────────────────────────────────────────────

local function trim(s)
  return (s:gsub('^%s+', ''):gsub('%s+$', ''))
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

--- Is this the TODO.md of a topic or sub folder?
local function is_topic_buf(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == '' then
    return false
  end
  local path, root = norm_path(name), (norm_path(M.config.root):gsub('/+$', ''))
  if path:sub(1, #root + 1) ~= root .. '/' then
    return false
  end
  local parts = vim.split(path:sub(#root + 2), '/')
  if #parts < 2 or #parts > MAX_DEPTH + 1 or parts[#parts]:lower() ~= TODO_NAME:lower() then
    return false
  end
  for _, part in ipairs(parts) do
    if part:sub(1, 1) == '.' then
      return false
    end
  end
  return true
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

--- Parse TODO.md lines. Returns the top-level tasks; subtasks are in task.children.
--- A heading ends the current task chain.
function M.parse(lines)
  local tasks = {}
  local stack = {} -- open task chain for subtask nesting
  local in_fence = false

  for i, line in ipairs(lines) do
    if line:match '^%s*```' or line:match '^%s*~~~' then
      in_fence = not in_fence
      stack = {}
    elseif not in_fence then
      if line:match '^#+%s' then
        stack = {}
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
          }
          while #stack > 0 and stack[#stack].indent >= task.indent do
            table.remove(stack)
          end
          if #stack > 0 then
            table.insert(stack[#stack].children, task)
          else
            table.insert(tasks, task)
          end
          table.insert(stack, task)
        elseif line:match '^%S' then
          stack = {} -- unindented paragraph text ends the task chain
        end
      end
    end
  end
  return tasks
end

-- ── Files ────────────────────────────────────────────────────────────────────

local function find_buf(path)
  local key = norm_path(path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= '' and vim.api.nvim_buf_is_loaded(buf) and norm_path(name) == key then
      return buf
    end
  end
end

--- Unsaved buffer content wins; otherwise the file on disk (it may have been changed outside of nvim).
local function read_lines(path)
  local buf = find_buf(path)
  if buf and vim.bo[buf].modified then
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  if vim.fn.filereadable(path) == 1 then
    return vim.fn.readfile(path)
  end
  return buf and vim.api.nvim_buf_get_lines(buf, 0, -1, false) or {}
end

--- Loaded and up-to-date buffer for a file that is about to be edited. nil if it cannot be loaded.
local function open_buf(path)
  local buf = find_buf(path)
  if not buf then
    buf = vim.fn.bufadd(path)
    if not pcall(vim.fn.bufload, buf) then
      return nil
    end
  elseif not vim.bo[buf].modified and vim.fn.filereadable(path) == 1 then
    if not vim.deep_equal(vim.fn.readfile(path), vim.api.nvim_buf_get_lines(buf, 0, -1, false)) then
      vim.api.nvim_buf_call(buf, function()
        vim.cmd 'silent edit'
      end)
    end
  end
  vim.bo[buf].buflisted = true
  return buf
end

--- Returns true, or false and Vim's error message.
local function write_buf(buf)
  local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
    vim.cmd 'silent write'
  end)
  return ok, not ok and (tostring(err):match 'E%d+:[^\n]*' or tostring(err)) or nil
end

--- The inbox followed by every folder up to MAX_DEPTH, each with its tasks.
--- inbox_lines: use these instead of reading the inbox.
function M.collect(inbox_lines)
  local root = M.config.root
  local inbox = { inbox = true, depth = 0, name = 'Eingang', label = 'Eingang', dir = root, path = M.config.file }
  local sources = { inbox }

  local function scan(base, depth, parent)
    for _, name in ipairs(list_dirs(base)) do
      local dir = base .. '/' .. name
      local src = {
        depth = depth,
        name = name,
        label = parent and (parent.label .. ' › ' .. name) or name,
        dir = dir,
        path = dir .. '/' .. TODO_NAME,
        parent = parent,
      }
      table.insert(sources, src)
      if depth < MAX_DEPTH then
        scan(dir, depth + 1, src)
      end
    end
  end
  scan(root, 1, nil)

  for _, src in ipairs(sources) do
    src.tasks = M.parse(src.inbox and inbox_lines or read_lines(src.path))
  end
  return sources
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

local function count_overdue(tasks)
  local n, t = 0, today()
  for _, task in ipairs(tasks) do
    if task.status ~= 'done' and task.due and task.due < t then
      n = n + 1
    end
    n = n + count_overdue(task.children)
  end
  return n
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

-- ── Virtual overview ─────────────────────────────────────────────────────────

local enabled = {} -- buf → bool

--- virt_lines above line 1 are only visible with topfill > 0.
local function reveal_overview(buf, wins)
  for _, win in ipairs(wins or vim.fn.win_findbuf(buf)) do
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

--- Windows in which the overview is currently scrolled into view.
local function showing_overview(buf)
  return vim.tbl_filter(function(win)
    local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
    return view.topline == 1 and view.topfill > 0
  end, vim.fn.win_findbuf(buf))
end

function M.render_overview(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local shown = showing_overview(buf) -- redrawing the extmark would hide it again
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.b[buf].todo_topics_height = 0
  if not is_todo_buf(buf) or enabled[buf] == false or not M.config.overview or vim.api.nvim_buf_line_count(buf) == 0 then
    return
  end

  local sources = M.collect(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  local inbox = sources[1]
  local vl = {}
  local n_open, n_overdue = 0, 0
  for _, src in ipairs(sources) do
    n_open = n_open + count(src.tasks)
    n_overdue = n_overdue + count_overdue(src.tasks)
  end

  local header = { { ' 󰄲 Aufgaben', 'TodoTopicsHeader' }, { ('  ·  %d offen'):format(n_open), 'TodoTopicsDim' } }
  if n_overdue > 0 then
    table.insert(header, { ('  ·  %d überfällig'):format(n_overdue), 'TodoTopicsOverdue' })
  end
  table.insert(header, { '   (<leader>ol für Details)', 'TodoTopicsDim' })
  table.insert(vl, header)

  local function walk(tasks, depth)
    for _, task in ipairs(tasks) do
      if visible(task, false) then
        local icon = status_icon(task)
        local hl = task.status == 'done' and 'TodoTopicsDone' or 'TodoTopicsInbox'
        local chunks = { { string.rep('  ', depth + 2), 'Normal' }, { icon, hl }, { task_text(task), hl } }
        local d = due_chunk(task)
        if d then
          table.insert(chunks, d)
        end
        table.insert(vl, chunks)
        walk(task.children, depth + 1)
      end
    end
  end

  local inbox_open = count(inbox.tasks)
  if inbox_open > 0 then
    table.insert(vl, { { '  ' .. ICON.inbox .. ('Eingang: %d nicht einsortiert'):format(inbox_open), 'TodoTopicsInbox' } })
    walk(inbox.tasks, 0)
  else
    table.insert(vl, { { '  ' .. ICON.inbox .. 'Eingang leer', 'TodoTopicsDim' } })
  end

  for _, src in ipairs(sources) do
    local open = count(src.tasks)
    if not src.inbox and open > 0 then
      local chunks = { { '  ' .. ICON.topic .. src.label, 'TodoTopicsTopic' }, { ('  %d offen'):format(open), 'TodoTopicsDim' } }
      local overdue = count_overdue(src.tasks)
      if overdue > 0 then
        table.insert(chunks, { ('  · %d überfällig'):format(overdue), 'TodoTopicsOverdue' })
      end
      table.insert(vl, chunks)
    end
  end
  table.insert(vl, { { string.rep('─', 60), 'TodoTopicsDim' } })

  vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_lines = vl, virt_lines_above = true })
  vim.b[buf].todo_topics_height = #vl
  reveal_overview(buf, shown)
end

local function render_all()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and is_todo_buf(buf) then
      M.render_overview(buf)
    end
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

--- Write a changed buffer if no window shows it (otherwise leave it like a normal edit).
local function autosave(buf)
  if #vim.fn.win_findbuf(buf) == 0 then
    local ok, err = write_buf(buf)
    if not ok then
      vim.notify('todo_topics: Speichern fehlgeschlagen: ' .. err, vim.log.levels.ERROR)
    end
  end
  render_all()
end

local function set_status(path, task, new)
  local buf = open_buf(path)
  local line = buf and vim.api.nvim_buf_get_lines(buf, task.line - 1, task.line, false)[1]
  local _, _, text = (line or ''):match(TASK_PAT)
  if text ~= task.text then
    vim.notify('todo_topics: Datei hat sich geändert, bitte erneut versuchen', vim.log.levels.WARN)
    return
  end
  local ws, rest = line:match '^(%s*[-*+] )%[[ xX%-]%](.*)$'
  vim.api.nvim_buf_set_lines(buf, task.line - 1, task.line, false, { ws .. '[' .. new .. ']' .. rest })
  autosave(buf)
end

local function open_dir(dir)
  local ok, yazi = pcall(require, 'yazi')
  if ok then
    yazi.yazi(nil, dir)
  else
    vim.cmd.edit(vim.fn.fnameescape(dir))
  end
end

--- notes.md of the folder, else of its parent folder, else a new one in the folder.
local function open_notes(src)
  local s = src
  while s do
    if vim.fn.filereadable(s.dir .. '/notes.md') == 1 then
      vim.cmd.edit(vim.fn.fnameescape(s.dir .. '/notes.md'))
      return
    end
    s = s.parent
  end
  vim.cmd.edit(vim.fn.fnameescape(src.dir .. '/notes.md')) -- new file, created on :w
end

-- ── Moving tasks ─────────────────────────────────────────────────────────────

--- Last line of the block of the task at line s: everything indented deeper (subtasks, notes).
local function block_end(lines, s)
  local width = indent_width(lines[s]:match '^%s*')
  local last, in_fence = s, false
  for i = s + 1, #lines do
    local ws, rest = lines[i]:match '^(%s*)(.*)$'
    if not in_fence and rest ~= '' and indent_width(ws) <= width then
      break
    end
    if rest:match '^```' or rest:match '^~~~' then
      in_fence = not in_fence
    end
    if rest ~= '' then
      last = i
    end
  end
  return last
end

local function task_lines(tasks, out)
  for _, task in ipairs(tasks) do
    out[task.line] = true
    task_lines(task.children, out)
  end
  return out
end

--- Innermost task whose block contains lnum: returns first and last line.
local function block_at(lines, lnum)
  local starts = task_lines(M.parse(lines), {})
  for s = lnum, 1, -1 do
    if starts[s] then
      local e = block_end(lines, s)
      if e >= lnum then
        return s, e
      end
    end
  end
end

--- The block without the indentation of its first line.
local function dedent(block)
  local prefix = block[1]:match '^%s*'
  local width = indent_width(prefix)
  return vim.tbl_map(function(line)
    if line:sub(1, #prefix) == prefix then
      return line:sub(#prefix + 1)
    end
    local ws, rest = line:match '^(%s*)(.*)$'
    return rest == '' and '' or string.rep(' ', math.max(indent_width(ws) - width, 0)) .. rest
  end, block)
end

--- Target file content with the block inserted after the last task block, else appended.
local function with_block(lines, block)
  if #lines == 0 or (#lines == 1 and lines[1] == '') then
    return vim.list_extend({}, block)
  end
  local at = 0
  for lnum in pairs(task_lines(M.parse(lines), {})) do
    at = math.max(at, block_end(lines, lnum))
  end
  local out = vim.list_extend({}, lines)
  local insert = vim.list_extend({}, block)
  if at == 0 then
    at = #out
    if out[at] ~= '' then
      table.insert(insert, 1, '')
    end
  end
  for i, line in ipairs(insert) do
    table.insert(out, at + i, line)
  end
  return out
end

--- Move lines s..e of the source file into the TODO.md of dir. The target is written first,
--- so a failure leaves the source untouched.
local function transfer(source_path, s, block, dir)
  local e = s + #block - 1
  local source = open_buf(source_path)
  if not source or not vim.deep_equal(vim.api.nvim_buf_get_lines(source, s - 1, e, false), block) then
    vim.notify('todo_topics: Datei hat sich geändert, nichts verschoben', vim.log.levels.WARN)
    return false
  end

  local path = dir .. '/' .. TODO_NAME
  local made = pcall(vim.fn.mkdir, dir, 'p')
  local target = made and open_buf(path)
  if not target then
    vim.notify('todo_topics: ' .. path .. ' kann nicht geöffnet werden, nichts verschoben', vim.log.levels.ERROR)
    return false
  end
  local before, modified = vim.api.nvim_buf_get_lines(target, 0, -1, false), vim.bo[target].modified
  vim.api.nvim_buf_set_lines(target, 0, -1, false, with_block(before, dedent(block)))
  local ok, err = write_buf(target)
  if not ok then
    vim.api.nvim_buf_set_lines(target, 0, -1, false, before)
    vim.bo[target].modified = modified
    vim.notify('todo_topics: nichts verschoben, Schreiben fehlgeschlagen: ' .. err, vim.log.levels.ERROR)
    return false
  end

  -- don't leave two blank lines behind
  local prev = s > 1 and vim.api.nvim_buf_get_lines(source, s - 2, s - 1, false)[1]
  if (s == 1 or prev == '') and vim.api.nvim_buf_get_lines(source, e, e + 1, false)[1] == '' then
    e = e + 1
  end
  vim.api.nvim_buf_set_lines(source, s - 1, e, false, {})
  autosave(source)
  vim.notify('Verschoben nach ' .. vim.fn.fnamemodify(path, ':~'))
  return true
end

--- A new folder must be <Topic> or <Topic>/<Sub>, otherwise its TODO.md would not be listed.
local function valid_folder(name)
  local parts = vim.split(name, '/')
  if #parts > MAX_DEPTH then
    return false
  end
  for _, part in ipairs(parts) do
    if trim(part) == '' or part:sub(1, 1) == '.' then
      return false
    end
  end
  return true
end

--- Pick a folder and move the task at lnum (with subtasks and notes) into its TODO.md.
function M.move_task(path, lnum, done_cb)
  local buf = open_buf(path)
  if not buf then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local s, e = block_at(lines, lnum)
  if not s then
    vim.notify('todo_topics: hier ist keine Aufgabe', vim.log.levels.WARN)
    return
  end
  local block = vim.list_slice(lines, s, e)

  local choices = {}
  for _, src in ipairs(M.collect()) do
    if not src.inbox and norm_path(src.path) ~= norm_path(path) then
      table.insert(choices, src)
    end
  end
  table.insert(choices, { new = true, label = '+ Neuer Ordner…' })

  local function go(dir)
    if transfer(path, s, block, dir) and done_cb then
      done_cb()
    end
  end

  local _, _, text = block[1]:match(TASK_PAT)
  vim.ui.select(choices, {
    prompt = 'Verschieben: ' .. text,
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if not choice then
      return
    end
    if not choice.new then
      go(choice.dir)
      return
    end
    local root = vim.fn.fnamemodify(M.config.root, ':~')
    vim.ui.input({ prompt = 'Neuer Ordner in ' .. root .. '/ (Thema oder Thema/Unterthema): ' }, function(name)
      name = name and trim(name):gsub('/+$', '')
      if not name or name == '' then
        return
      end
      if not valid_folder(name) then
        vim.notify('todo_topics: ungültiger Ordnername: ' .. name, vim.log.levels.WARN)
        return
      end
      go(M.config.root .. '/' .. name)
    end)
  end)
end

-- ── Floating task window ─────────────────────────────────────────────────────

local float = { win = nil, buf = nil, show_done = false, items = {}, prev_win = nil }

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
  local sources = M.collect()
  local lines, hls, items = { '' }, {}, {}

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

  local function walk(tasks, depth, src)
    for _, task in ipairs(tasks) do
      if visible(task, float.show_done) then
        local icon, hl = status_icon(task)
        local text_hl = nil
        if task.status == 'done' then
          text_hl = 'TodoTopicsDone'
        elseif src.inbox then
          hl, text_hl = 'TodoTopicsInbox', 'TodoTopicsInbox'
        end
        local chunks = { { string.rep('  ', depth + 2) }, { icon, hl }, { task_text(task), text_hl } }
        local d = due_chunk(task)
        if d then
          table.insert(chunks, d)
        end
        add(chunks, { kind = 'task', task = task, source = src })
        walk(task.children, depth + 1, src)
      end
    end
  end

  local n_open, n_inbox = 0, 0
  for _, src in ipairs(sources) do
    local open, total = count(src.tasks)
    n_open = n_open + open
    if src.inbox then
      n_inbox = open
    end
    if src.depth < 2 then
      add({ { '' } }, nil)
    end
    local indent = src.depth == 2 and '  ' or ''
    local icon = src.inbox and ICON.inbox or src.depth == 2 and ICON.sub or ICON.topic
    local hl = src.inbox and 'TodoTopicsInbox' or src.depth == 2 and 'TodoTopicsSub' or 'TodoTopicsTopic'
    add({
      { indent .. icon .. src.name, hl },
      { total > 0 and ('  [%d/%d]'):format(open, total) or '', 'TodoTopicsDim' },
    }, { kind = 'section', source = src })
    walk(src.tasks, src.depth == 2 and 1 or 0, src)
  end

  lines[1] = (' 󰄲 %d offen   ·   %d im Eingang   ·   erledigte: %s'):format(n_open, n_inbox, float.show_done and 'sichtbar' or 'versteckt')
  table.insert(hls, { 0, 0, #lines[1], 'TodoTopicsHeader' })
  return lines, hls, items
end

local function item_key(it)
  return it.kind .. ':' .. it.source.path .. (it.task and (':' .. it.task.text) or '')
end

local function render_float(keep)
  if not (float.buf and vim.api.nvim_buf_is_valid(float.buf)) then
    return
  end
  local lines, hls, items = build_float()
  float.items = items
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

local function leave_float()
  close_float()
  if float.prev_win and vim.api.nvim_win_is_valid(float.prev_win) then
    vim.api.nvim_set_current_win(float.prev_win)
  end
end

local function jump_to(path, lnum)
  leave_float()
  local buf = open_buf(path)
  if not buf then
    return
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(w) == buf then
      vim.api.nvim_set_current_win(w)
      break
    end
  end
  vim.cmd.buffer(buf)
  vim.api.nvim_win_set_cursor(0, { math.min(math.max(lnum, 1), vim.api.nvim_buf_line_count(buf)), 0 })
  vim.cmd 'normal! zvzz'
end

local actions = {}

function actions.jump()
  local it = float_item()
  if it then
    jump_to(it.source.path, it.task and it.task.line or 1)
  end
end

local function toggle_with(fn)
  return function()
    local it = float_item()
    if not it or it.kind ~= 'task' then
      return
    end
    local keep = keep_ref()
    set_status(it.source.path, it.task, fn(it.task.status))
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

function actions.move()
  local it = float_item()
  if not it or it.kind ~= 'task' then
    return
  end
  local keep = keep_ref()
  M.move_task(it.source.path, it.task.line, function()
    if float.win and vim.api.nvim_win_is_valid(float.win) then
      vim.api.nvim_set_current_win(float.win)
      render_float(keep)
    end
  end)
end

function actions.dir()
  local it = float_item()
  if it then
    leave_float()
    open_dir(it.source.dir)
  end
end

function actions.notes()
  local it = float_item()
  if it then
    leave_float()
    open_notes(it.source)
  end
end

function M.open_tasks()
  if float.win and vim.api.nvim_win_is_valid(float.win) then
    vim.api.nvim_set_current_win(float.win)
    return
  end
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
    footer = ' <CR> springen  x abhaken  - in Arbeit  m verschieben  d erledigte  o Ordner  n notes  q schließen ',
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
  map('m', actions.move)
  map('r', function()
    render_float(keep_ref())
  end)
  map('q', close_float)
  map('<Esc>', close_float)

  vim.api.nvim_create_autocmd('WinLeave', {
    buffer = float.buf,
    callback = function()
      -- defer: the folder picker (m) briefly leaves the window; only close if focus really moved elsewhere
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

local timers = {}

local function attach(buf)
  if vim.b[buf].todo_topics_attached then
    return
  end
  vim.b[buf].todo_topics_attached = true

  vim.keymap.set('n', '<leader>om', function()
    M.move_task(vim.api.nvim_buf_get_name(buf), vim.api.nvim_win_get_cursor(0)[1])
  end, { buffer = buf, desc = 'Todo: Aufgabe in Ordner [m]oven' })
  if not is_todo_buf(buf) then
    return -- the overview only exists in the inbox
  end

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
    TodoTopicsInbox = 'DiagnosticError',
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
  -- the counts in the overview depend on the other TODO.md files
  vim.api.nvim_create_autocmd({ 'BufWritePost', 'BufReadPost' }, {
    group = group,
    pattern = '*.md',
    callback = vim.schedule_wrap(render_all),
  })
  vim.api.nvim_create_autocmd('FocusGained', { group = group, callback = vim.schedule_wrap(render_all) })
  vim.api.nvim_create_autocmd({ 'BufEnter', 'BufWinEnter' }, {
    group = group,
    pattern = '*.md',
    callback = function(args)
      if is_todo_buf(args.buf) then
        attach(args.buf)
        M.render_overview(args.buf)
        if args.event == 'BufWinEnter' then
          reveal_overview(args.buf)
        end
      elseif is_topic_buf(args.buf) then
        attach(args.buf)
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
    if vim.api.nvim_buf_is_loaded(buf) and (is_todo_buf(buf) or is_topic_buf(buf)) then
      attach(buf)
      M.render_overview(buf)
    end
  end
end

return M
