-- todo_topics.lua
-- Inbox + one TODO.md per folder:
--   $TODO_NOTE                      inbox (time tracking, scratchpad, new tasks)
--   $TODO_ROOT/<Topic>/TODO.md
--   $TODO_ROOT/<Topic>/<Sub>/TODO.md
-- Every "- [ ]" line is a task (indented ones are subtasks). Tasks in the inbox are
-- "not sorted yet" and get moved into a folder's TODO.md.
-- Exception: tasks under the level-1 heading "# TODOs" of the inbox file may stay there.
-- They count as assigned: listed as "TODOs" like a folder, on the board each is its own card.
--
-- Status lives in the checkbox:
--   [ ] backlog   [>] next   [-] in progress   [?] waiting   [x] done
-- Waiting tasks end in "@Name seit:YYYY-MM-DD". "!" right after the box = important.
-- Due date: due:YYYY-MM-DD
--
-- Features
--   * virtual overview above line 1 of the inbox (extmark, not real text):
--     inbox tasks in red, below that the number of open tasks per folder
--   * :TodoTasks kanban board over all folders or one folder (lua/todo_topics/board.lua)
--   * buffer-local in any of these TODO.md files, for the task at the cursor:
--     <leader>om move to folder, <leader>os set status, <leader>oi toggle important

local M = {}

M.config = {
  root = nil, -- $TODO_ROOT
  file = nil, -- $TODO_NOTE
  overview = true,
  tab_width = 4,
}

local ns = vim.api.nvim_create_namespace 'todo_topics'

local ICON = { inbox = '󰚇 ', topic = '󰉋 ' }

--- In board order. mark is the character inside the checkbox.
M.STATUS = {
  { id = 'backlog', mark = ' ', title = 'Backlog', icon = '󰄱 ', hl = 'TodoTopicsOpen' },
  { id = 'next', mark = '>', title = 'Als nächstes', icon = '󰁔 ', hl = 'TodoTopicsNext' },
  { id = 'progress', mark = '-', title = 'In Arbeit', icon = '󰥔 ', hl = 'TodoTopicsProgress' },
  { id = 'waiting', mark = '?', title = 'Wartet', icon = '󰏤 ', hl = 'TodoTopicsWaiting' },
  { id = 'done', mark = 'x', title = 'Erledigt', icon = '󰱒 ', hl = 'TodoTopicsDone' },
}

local STATUS_BY_ID, STATUS_BY_MARK = {}, {}
for _, st in ipairs(M.STATUS) do
  STATUS_BY_ID[st.id], STATUS_BY_MARK[st.mark] = st, st
end
STATUS_BY_MARK.X = STATUS_BY_ID.done

local MAX_DEPTH = 2 -- <Topic>/<Sub>
local TODO_NAME = 'TODO.md'
local ASSIGNED = 'TODOs' -- heading in the inbox file for tasks that are assigned but stay there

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

local function is_inbox(path)
  return path ~= '' and M.config.file ~= nil and norm_path(path) == norm_path(M.config.file)
end

local function is_todo_buf(buf)
  return is_inbox(vim.api.nvim_buf_get_name(buf))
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

local TASK_PAT = '^(%s*)[-*+] %[([ xX%->%?])%] (.*)$'
local DATE = '%d%d%d%d%-%d%d%-%d%d'

local function indent_width(ws)
  local w = 0
  for c in ws:gmatch '.' do
    w = w + (c == '\t' and M.config.tab_width or 1)
  end
  return w
end

local function is_important(text)
  return text:match '^!%s' ~= nil or text:match '%s!$' ~= nil
end

local function without_important(text)
  return (text:gsub('^!%s+', ''):gsub('%s+!$', ''))
end

--- Who a task is waiting on: the "@Name" before "seit:", else the last "@Name".
local function waiting_on(text)
  local name = text:match('%f[^%s%z]@(%S+)%s+seit:' .. DATE)
  if name then
    return name
  end
  for found in (' ' .. text):gmatch '%s@(%S+)' do
    name = found
  end
  return name
end

--- Task text without the markers that are displayed separately.
function M.title_of(text)
  text = text:gsub('%s*due:' .. DATE, '')
  text = text:gsub('%s*@%S+%s+seit:' .. DATE, ''):gsub('%s*seit:' .. DATE, '')
  return trim(without_important(trim(text)))
end

local function is_assigned_heading(title)
  return title:lower() == ASSIGNED:lower()
end

--- First and last line of the "# TODOs" section, or nil. It ends before the next level-1 heading.
local function section_range(lines)
  local first, in_fence = nil, false
  for i, line in ipairs(lines) do
    if line:match '^%s*```' or line:match '^%s*~~~' then
      in_fence = not in_fence
    elseif not in_fence and line:match '^#%s' then
      if first then
        return first, i - 1
      end
      if is_assigned_heading(trim((line:gsub('^#%s+', '')))) then
        first = i
      end
    end
  end
  if first then
    return first, #lines
  end
end

--- Parse TODO.md lines. Returns the top-level tasks; subtasks are in task.children.
--- A heading ends the current task chain. Each task knows the heading it sits under (task.heading)
--- and whether that is inside a "# TODOs" section (task.assigned, only relevant for the inbox).
function M.parse(lines)
  local tasks = {}
  local stack = {} -- open task chain for subtask nesting
  local in_fence = false
  local heading
  local assigned = false

  for i, line in ipairs(lines) do
    if line:match '^%s*```' or line:match '^%s*~~~' then
      in_fence = not in_fence
      stack = {}
    elseif not in_fence then
      if line:match '^#+%s' then
        stack = {}
        heading = trim((line:gsub('^#+%s+', '')))
        if line:match '^#%s' then
          assigned = is_assigned_heading(heading)
        end
      else
        local ws, mark, text = line:match(TASK_PAT)
        if ws then
          local task = {
            line = i,
            indent = indent_width(ws),
            status = STATUS_BY_MARK[mark].id,
            text = text,
            heading = heading,
            assigned = assigned,
            title = M.title_of(text),
            important = is_important(text),
            due = text:match('due:(' .. DATE .. ')'),
            since = text:match('seit:(' .. DATE .. ')'),
            waiting_on = mark == '?' and waiting_on(text) or nil,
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

--- The inbox, its "# TODOs" section and every folder up to MAX_DEPTH, each with its tasks.
--- inbox_lines: use these instead of reading the inbox.
function M.collect(inbox_lines)
  local root = M.config.root
  local inbox = { inbox = true, depth = 0, name = 'Eingang', label = 'Eingang', dir = root, path = M.config.file }
  local assigned = {
    assigned = true,
    depth = 0,
    name = ASSIGNED,
    label = ASSIGNED,
    dir = vim.fn.fnamemodify(M.config.file, ':h'),
    path = M.config.file,
  }
  local sources = { inbox, assigned }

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

  inbox.tasks, assigned.tasks = {}, {}
  for _, task in ipairs(M.parse(inbox_lines or read_lines(M.config.file))) do
    table.insert(task.assigned and assigned.tasks or inbox.tasks, task)
  end
  for _, src in ipairs(sources) do
    src.tasks = src.tasks or M.parse(read_lines(src.path))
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

local function status_icon(task)
  local st = STATUS_BY_ID[task.status]
  return st.icon, st.hl
end

local function count_status(tasks, pred)
  local n = 0
  for _, task in ipairs(tasks) do
    n = n + (pred(task) and 1 or 0) + count_status(task.children, pred)
  end
  return n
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
        local text = (task.important and '! ' or '') .. task.title
        if task.waiting_on then
          text = text .. '  @' .. task.waiting_on
        end
        local chunks = { { string.rep('  ', depth + 2), 'Normal' }, { icon, hl }, { text, hl } }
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
      for _, extra in ipairs {
        {
          '  · %d in Arbeit',
          'TodoTopicsProgress',
          function(t)
            return t.status == 'progress'
          end,
        },
        {
          '  · %d wartet',
          'TodoTopicsWaiting',
          function(t)
            return t.status == 'waiting'
          end,
        },
        {
          '  · %d wichtig',
          'TodoTopicsImportant',
          function(t)
            return t.important and t.status ~= 'done'
          end,
        },
      } do
        local n = count_status(src.tasks, extra[3])
        if n > 0 then
          table.insert(chunks, { extra[1]:format(n), extra[2] })
        end
      end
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

--- Rewrite the checkbox line of a task with fn(mark, text) → mark, text.
local function edit_task(path, task, fn)
  local buf = open_buf(path)
  local line = buf and vim.api.nvim_buf_get_lines(buf, task.line - 1, task.line, false)[1]
  local _, mark, text = (line or ''):match(TASK_PAT)
  if text ~= task.text then
    vim.notify('todo_topics: Datei hat sich geändert, bitte erneut versuchen', vim.log.levels.WARN)
    return false
  end
  local prefix = line:match '^(%s*[-*+] )'
  mark, text = fn(mark, text)
  vim.api.nvim_buf_set_lines(buf, task.line - 1, task.line, false, { ('%s[%s] %s'):format(prefix, mark, text) })
  autosave(buf)
  return true
end

--- Set a status. 'waiting' asks for a name first and records the date; leaving it removes both.
function M.set_status(path, task, id, done_cb)
  local function apply(name)
    local ok = edit_task(path, task, function(mark, text)
      if mark == '?' or id == 'waiting' then
        text = text:gsub('%s*@%S+%s+seit:' .. DATE, ''):gsub('%s*seit:' .. DATE, '')
      end
      if id == 'waiting' then
        if name ~= '' then
          local tail = '%s+@' .. vim.pesc(name) .. '$'
          text = text:gsub(tail, '') .. ' @' .. name
        end
        text = text .. ' seit:' .. today()
      end
      return STATUS_BY_ID[id].mark, text
    end)
    if ok and done_cb then
      done_cb()
    end
  end
  if id ~= 'waiting' then
    apply()
    return
  end
  vim.ui.input({ prompt = 'Warte auf (leer = ohne Name): ', default = task.waiting_on or '' }, function(name)
    if name then
      apply((trim(name):gsub('^@', ''):gsub('%s+', '-')))
    end
  end)
end

function M.toggle_important(path, task, done_cb)
  local ok = edit_task(path, task, function(mark, text)
    return mark, is_important(text) and without_important(text) or ('! ' .. text)
  end)
  if ok and done_cb then
    done_cb()
  end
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

local function insert_at(lines, at, block)
  local out = vim.list_extend({}, lines)
  for i, line in ipairs(block) do
    table.insert(out, at + i, line)
  end
  return out
end

--- Last line of the last task block that starts within lines first..last, else 0.
local function last_task_end(lines, first, last, skip_first, skip_last)
  local at = 0
  for lnum in pairs(task_lines(M.parse(lines), {})) do
    local skipped = skip_first and lnum >= skip_first and lnum <= skip_last
    if lnum >= first and lnum <= last and not skipped then
      at = math.max(at, block_end(lines, lnum))
    end
  end
  return at
end

--- Target file content with the block inserted after the last task block, else appended.
--- In the inbox file, assigned chooses between the "# TODOs" section (created at the end if
--- missing) and the unsorted tasks outside of it.
local function with_block(lines, block, path, assigned)
  if #lines == 0 or (#lines == 1 and lines[1] == '') then
    lines = {}
  end
  local first, last
  if is_inbox(path) then
    first, last = section_range(lines)
  end

  if assigned and first then
    local at = last_task_end(lines, first, last)
    if at > 0 then
      return insert_at(lines, at, block)
    end
    at = last
    while at > first and lines[at] == '' do
      at = at - 1
    end
    local insert = vim.list_extend({ '' }, block)
    if at < #lines and lines[at + 1] ~= '' then
      table.insert(insert, '')
    end
    return insert_at(lines, at, insert)
  end

  if assigned then
    local insert = vim.list_extend({ '# ' .. ASSIGNED, '' }, block)
    if #lines > 0 and lines[#lines] ~= '' then
      table.insert(insert, 1, '')
    end
    return insert_at(lines, #lines, insert)
  end

  local at = last_task_end(lines, 1, #lines, first, last)
  if at > 0 then
    return insert_at(lines, at, block)
  end
  if first then -- no unsorted task yet: right above the section
    local insert = vim.list_extend({}, block)
    table.insert(insert, '')
    if first > 1 and lines[first - 1] ~= '' then
      table.insert(insert, 1, '')
    end
    return insert_at(lines, first - 1, insert)
  end
  local insert = vim.list_extend({}, block)
  if #lines > 0 and lines[#lines] ~= '' then
    table.insert(insert, 1, '')
  end
  return insert_at(lines, #lines, insert)
end

--- Last line to delete when removing lines s..e: don't leave two blank lines behind.
local function removal_end(lines, s, e)
  if (s == 1 or lines[s - 1] == '') and lines[e + 1] == '' then
    return e + 1
  end
  return e
end

--- Move lines s..e of the source file into the target (a source of M.collect or a new folder).
--- The target is written first, so a failure leaves the source untouched.
local function transfer(source_path, s, block, dest)
  local e = s + #block - 1
  local source = open_buf(source_path)
  if not source or not vim.deep_equal(vim.api.nvim_buf_get_lines(source, s - 1, e, false), block) then
    vim.notify('todo_topics: Datei hat sich geändert, nichts verschoben', vim.log.levels.WARN)
    return false
  end

  local path = dest.path

  -- from the inbox into its own "# TODOs" section: one change, the line numbers shift
  if norm_path(path) == norm_path(source_path) then
    local lines = vim.api.nvim_buf_get_lines(source, 0, -1, false)
    local last = removal_end(lines, s, e)
    for _ = s, last do
      table.remove(lines, s)
    end
    vim.api.nvim_buf_set_lines(source, 0, -1, false, with_block(lines, dedent(block), path, dest.assigned))
    autosave(source)
    vim.notify('Verschoben nach ' .. dest.label)
    return true
  end

  local made = pcall(vim.fn.mkdir, vim.fn.fnamemodify(path, ':h'), 'p')
  local target = made and open_buf(path)
  if not target then
    vim.notify('todo_topics: ' .. path .. ' kann nicht geöffnet werden, nichts verschoben', vim.log.levels.ERROR)
    return false
  end
  local before, modified = vim.api.nvim_buf_get_lines(target, 0, -1, false), vim.bo[target].modified
  vim.api.nvim_buf_set_lines(target, 0, -1, false, with_block(before, dedent(block), path, dest.assigned))
  local ok, err = write_buf(target)
  if not ok then
    vim.api.nvim_buf_set_lines(target, 0, -1, false, before)
    vim.bo[target].modified = modified
    vim.notify('todo_topics: nichts verschoben, Schreiben fehlgeschlagen: ' .. err, vim.log.levels.ERROR)
    return false
  end

  e = removal_end(vim.api.nvim_buf_get_lines(source, 0, -1, false), s, e)
  vim.api.nvim_buf_set_lines(source, s - 1, e, false, {})
  autosave(source)
  vim.notify('Verschoben nach ' .. (dest.assigned and dest.label or vim.fn.fnamemodify(path, ':~')))
  return true
end

--- Append a new top-level task to the TODO.md at path. text may contain "!" / "due:YYYY-MM-DD".
--- done_cb(title) is called with the parsed title once the task is in.
--- assigned: path is the inbox file and the task belongs into its "# TODOs" section.
function M.add_task(path, text, status_id, done_cb, assigned)
  text = trim(text)
  if text == '' then
    return false
  end
  pcall(vim.fn.mkdir, vim.fn.fnamemodify(path, ':h'), 'p') -- new folder
  local buf = open_buf(path)
  if not buf then
    vim.notify('todo_topics: ' .. path .. ' kann nicht geöffnet werden', vim.log.levels.ERROR)
    return false
  end
  if status_id == 'waiting' then
    text = text .. ' seit:' .. today()
  end
  local line = ('- [%s] %s'):format(STATUS_BY_ID[status_id or 'backlog'].mark, text)
  local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, with_block(before, { line }, path, assigned))
  autosave(buf)
  if done_cb then
    done_cb(M.title_of(text))
  end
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

--- Picker over "TODOs" and the folders (plus "+ Neuer Ordner…").
--- cb gets { dir, path, label, inbox?, assigned? }.
--- opts.prompt, opts.inbox: also offer the inbox, opts.exclude: TODO.md path to leave out,
--- opts.no_assigned: leave out "TODOs" (it shares its path with the inbox, so exclude ignores it).
function M.pick_folder(opts, cb)
  local choices = {}
  for _, src in ipairs(M.collect()) do
    local skip
    if src.assigned then
      skip = opts.no_assigned
    else
      skip = src.inbox and not opts.inbox or (opts.exclude and norm_path(src.path) == norm_path(opts.exclude))
    end
    if not skip then
      table.insert(choices, src)
    end
  end
  table.insert(choices, { new = true, label = '+ Neuer Ordner…' })

  vim.ui.select(choices, {
    prompt = opts.prompt,
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if not choice then
      return
    end
    if not choice.new then
      cb(choice)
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
      local dir = M.config.root .. '/' .. name
      cb { dir = dir, path = dir .. '/' .. TODO_NAME, label = (name:gsub('/', ' › ')) }
    end)
  end)
end

--- Pick a target and move the task at lnum (with subtasks and notes) there.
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

  local _, _, text = block[1]:match(TASK_PAT)
  local first, last = section_range(lines)
  local assigned = is_inbox(path) and first ~= nil and s > first and s <= last
  M.pick_folder({ prompt = 'Verschieben: ' .. text, exclude = path, no_assigned = assigned }, function(src)
    if transfer(path, s, block, src) and done_cb then
      done_cb()
    end
  end)
end

-- ── Board and cursor actions ─────────────────────────────────────────────────

M.open_buf, M.open_dir, M.open_notes = open_buf, open_dir, open_notes

--- The folder (<Topic> or <Topic>/<Sub>) that contains path, or nil.
function M.folder_of(path)
  if path == '' then
    return nil
  end
  local found
  for _, src in ipairs(M.collect()) do
    if not src.inbox and not src.assigned and vim.startswith(norm_path(path), (norm_path(src.dir):gsub('/*$', '/'))) then
      if not found or src.depth > found.depth then
        found = src
      end
    end
  end
  return found and found.dir
end

--- opts.dir: only show this folder.
function M.open_tasks(opts)
  require('todo_topics.board').open { dir = type(opts) == 'table' and opts.dir or nil }
end

function M.open_local_tasks()
  local dir = M.folder_of(vim.api.nvim_buf_get_name(0))
  if not dir then
    vim.notify('todo_topics: diese Datei liegt in keinem Todo-Ordner, zeige alles', vim.log.levels.INFO)
  end
  M.open_tasks { dir = dir }
end

local function task_at_cursor(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local s = block_at(lines, vim.api.nvim_win_get_cursor(0)[1])
  local function find(tasks)
    for _, task in ipairs(tasks) do
      local hit = task.line == s and task or find(task.children)
      if hit then
        return hit
      end
    end
  end
  local task = s and find(M.parse(lines))
  if not task then
    vim.notify('todo_topics: hier ist keine Aufgabe', vim.log.levels.WARN)
  end
  return task
end

local function pick_status(buf)
  local task = task_at_cursor(buf)
  if not task then
    return
  end
  vim.ui.select(M.STATUS, {
    prompt = 'Status: ' .. task.title,
    format_item = function(st)
      return st.icon .. st.title
    end,
  }, function(st)
    if st then
      M.set_status(vim.api.nvim_buf_get_name(buf), task, st.id)
    end
  end)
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
  vim.keymap.set('n', '<leader>os', function()
    pick_status(buf)
  end, { buffer = buf, desc = 'Todo: [s]tatus setzen' })
  vim.keymap.set('n', '<leader>oi', function()
    local task = task_at_cursor(buf)
    if task then
      M.toggle_important(vim.api.nvim_buf_get_name(buf), task)
    end
  end, { buffer = buf, desc = 'Todo: w[i]chtig umschalten' })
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
      timers[buf]:start(
        300,
        0,
        vim.schedule_wrap(function()
          M.render_overview(buf)
        end)
      )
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
    TodoTopicsSelected = 'Visual',
    TodoTopicsNext = 'DiagnosticInfo',
    TodoTopicsWaiting = 'DiagnosticWarn',
    TodoTopicsImportant = 'DiagnosticError',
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

  vim.api.nvim_create_user_command('TodoTasks', function()
    M.open_tasks()
  end, { desc = 'Todo: Kanban-Board' })
  vim.api.nvim_create_user_command('TodoOverview', function(a)
    M.toggle_overview(a.args)
  end, {
    nargs = '?',
    complete = function()
      return { 'toggle', 'on', 'off' }
    end,
    desc = 'Virtuelle Aufgaben-Übersicht in $TODO_NOTE',
  })

  -- the file may already be open (lazy-loading after VimEnter)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and (is_todo_buf(buf) or is_topic_buf(buf)) then
      attach(buf)
      M.render_overview(buf)
    end
  end
end

return M
