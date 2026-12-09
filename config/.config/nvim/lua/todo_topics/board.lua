-- Kanban board for todo_topics: one floating window per column.
-- Columns: Eingang (unsorted), Backlog, Als nächstes, In Arbeit, Wartet, Erledigt (toggle with d).
-- A card is a top-level task. A subtask gets its own card once it is next / in progress /
-- waiting, or when it is still open although its parent is done.

local todo = require 'todo_topics'

local M = {}

local ns = vim.api.nvim_create_namespace 'todo_topics_board'
local HELP = ' h/l Spalte  H/L Status ←→  a neu  x erledigt  w wartet  i wichtig  m verschieben  f nur Ordner  d Erledigte  <CR> Datei  o Ordner  n notes  q zu '
local TITLE_LINES = 3

local state = { cols = {}, focus = 1, show_done = false, filter = nil, prev_win = nil, help = nil }

local group = vim.api.nvim_create_augroup('todo_topics_board', { clear = true })

-- ── Cards ────────────────────────────────────────────────────────────────────

local function card_key(card)
  return card.source.path .. ':' .. card.task.title
end

local function subtask_counts(task)
  local done, total = 0, 0
  for _, c in ipairs(task.children) do
    local d, n = subtask_counts(c)
    done = done + d + (c.status == 'done' and 1 or 0)
    total = total + n + 1
  end
  return done, total
end

local function in_filter(src)
  if not state.filter then
    return true
  end
  return not src.inbox and (src.dir == state.filter or vim.startswith(src.dir, state.filter .. '/'))
end

--- column id → sorted cards
local function collect_cards()
  local by_column = { inbox = {} }
  for _, st in ipairs(todo.STATUS) do
    by_column[st.id] = {}
  end
  local order = 0

  local function walk(tasks, src, parent)
    for _, task in ipairs(tasks) do
      local own = not parent
        or task.status == 'next'
        or task.status == 'progress'
        or task.status == 'waiting'
        or (parent.status == 'done' and task.status ~= 'done')
      if own then
        order = order + 1
        local column = (src.inbox and task.status ~= 'done') and 'inbox' or task.status
        table.insert(by_column[column], { source = src, task = task, parent = parent, order = order })
      end
      walk(task.children, src, task)
    end
  end

  for _, src in ipairs(todo.collect()) do
    if in_filter(src) then
      walk(src.tasks, src, nil)
    end
  end

  -- important first, then due date, then longest waiting, then file order
  for _, cards in pairs(by_column) do
    table.sort(cards, function(a, b)
      local x, y = a.task, b.task
      if x.important ~= y.important then
        return x.important
      end
      if x.due ~= y.due then
        return (x.due or '9999') < (y.due or '9999')
      end
      if x.since ~= y.since then
        return (x.since or '9999') < (y.since or '9999')
      end
      return a.order < b.order
    end)
  end
  return by_column
end

-- ── Rendering ────────────────────────────────────────────────────────────────

local function wrap(text, width, max)
  local lines, line = {}, ''
  local function push()
    table.insert(lines, line)
    line = ''
  end
  for word in text:gmatch '%S+' do
    if line ~= '' and vim.fn.strdisplaywidth(line .. ' ' .. word) > width then
      push()
    end
    line = line == '' and word or (line .. ' ' .. word)
    while vim.fn.strdisplaywidth(line) > width do -- a single very long word
      local cut = vim.fn.strcharlen(line)
      while cut > 1 and vim.fn.strdisplaywidth(vim.fn.strcharpart(line, 0, cut)) > width do
        cut = cut - 1
      end
      local rest = vim.fn.strcharpart(line, cut)
      line = vim.fn.strcharpart(line, 0, cut)
      push()
      line = rest
    end
  end
  if line ~= '' then
    push()
  end
  if #lines > max then
    lines = vim.list_slice(lines, 1, max)
    lines[max] = vim.fn.strcharpart(lines[max], 0, width - 1) .. '…'
  end
  return lines
end

local function days_since(date)
  local y, m, d = date:match '(%d+)-(%d+)-(%d+)'
  local now = os.date '*t'
  local from = os.time { year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 12 }
  local to = os.time { year = now.year, month = now.month, day = now.day, hour = 12 }
  return math.floor((to - from) / 86400 + 0.5)
end

--- Dim lines below the card title, as lists of { text, hl }.
local function meta_chunks(card, width)
  local task, src = card.task, card.source
  local out = {}
  if task.status == 'waiting' then
    local who = task.waiting_on and ('@' .. task.waiting_on) or 'wartet'
    local age = task.since and (' seit %dd'):format(days_since(task.since)) or ''
    table.insert(out, { { who .. age, 'TodoTopicsWaiting' } })
  end
  local info = {}
  if not src.inbox and src.dir ~= state.filter then
    local label = vim.fn.strdisplaywidth(src.label) > width and src.name or src.label
    table.insert(info, { label, 'TodoTopicsDim' })
  end
  if task.due then
    local today = os.date '%Y-%m-%d'
    local hl = task.due < today and 'TodoTopicsOverdue' or task.due == today and 'TodoTopicsToday' or 'TodoTopicsDue'
    table.insert(info, { 'fällig ' .. task.due:sub(9, 10) .. '.' .. task.due:sub(6, 7) .. '.', hl })
  end
  local done, total = subtask_counts(task)
  if total > 0 then
    table.insert(info, { ('%d/%d'):format(done, total), 'TodoTopicsDim' })
  end
  if #info > 0 then
    table.insert(out, info)
  end
  if card.parent then
    table.insert(out, { { '↳ ' .. card.parent.title, 'TodoTopicsDim' } })
  end
  return out
end

local function draw_column(col)
  local width = vim.api.nvim_win_get_width(col.win)
  local lines, marks = {}, {}
  col.ranges = {}

  for i, card in ipairs(col.cards) do
    local first = #lines + 1
    local task = card.task
    local title = (task.important and '! ' or '') .. task.title
    local hl = col.id == 'inbox' and 'TodoTopicsInbox' or task.status == 'done' and 'TodoTopicsDone' or nil
    for n, text in ipairs(wrap(title, width - 2, TITLE_LINES)) do
      table.insert(lines, ' ' .. text)
      if hl then
        table.insert(marks, { #lines - 1, 0, #lines[#lines], hl })
      end
      if n == 1 and task.important then
        table.insert(marks, { #lines - 1, 1, 2, 'TodoTopicsImportant' })
      end
    end
    for _, chunks in ipairs(meta_chunks(card, width - 2)) do
      local line = ' '
      for _, chunk in ipairs(chunks) do
        local piece = wrap(chunk[1], width - 2, 1)[1]
        if line ~= ' ' and vim.fn.strdisplaywidth(line .. ' · ' .. piece) > width - 1 then
          table.insert(lines, line)
          line = ' '
        end
        if line ~= ' ' then
          line = line .. ' · '
        end
        table.insert(marks, { #lines, #line, #line + #piece, chunk[2] })
        line = line .. piece
      end
      table.insert(lines, line)
    end
    col.ranges[i] = { first, #lines }
    table.insert(lines, '')
  end

  vim.bo[col.buf].modifiable = true
  vim.api.nvim_buf_set_lines(col.buf, 0, -1, false, lines)
  vim.bo[col.buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(col.buf, ns, 0, -1)
  for _, m in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(col.buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4], priority = 200 })
  end
end

local selection_ns = vim.api.nvim_create_namespace 'todo_topics_board_selection'

--- Highlight the selected card of the focused column and scroll it into view.
local function draw_selection()
  for i, col in ipairs(state.cols) do
    vim.api.nvim_buf_clear_namespace(col.buf, selection_ns, 0, -1)
    col.sel = math.max(1, math.min(col.sel, #col.cards))
    local range = col.ranges[col.sel]
    if range and i == state.focus then
      for row = range[1], range[2] do
        vim.api.nvim_buf_set_extmark(col.buf, selection_ns, row - 1, 0, { line_hl_group = 'TodoTopicsSelected' })
      end
      local cursor = vim.api.nvim_win_get_cursor(col.win)[1]
      if cursor < range[1] or cursor > range[2] then
        vim.api.nvim_win_set_cursor(col.win, { range[1], 0 })
      end
    end
  end
end

local function focus(i)
  state.focus = math.max(1, math.min(i, #state.cols))
  vim.api.nvim_set_current_win(state.cols[state.focus].win)
  draw_selection()
end

-- ── Windows ──────────────────────────────────────────────────────────────────

local function is_open()
  return state.cols[1] ~= nil and vim.api.nvim_win_is_valid(state.cols[1].win)
end

function M.close()
  vim.api.nvim_clear_autocmds { group = group }
  local wins = vim.tbl_map(function(col)
    return col.win
  end, state.cols)
  table.insert(wins, state.help)
  state.cols, state.help = {}, nil
  for _, win in ipairs(wins) do
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
end

local function column_ids(by_column)
  local ids = {}
  if not state.filter then
    table.insert(ids, 'inbox')
  end
  for _, st in ipairs(todo.STATUS) do
    if st.id ~= 'done' or state.show_done then
      table.insert(ids, st.id)
    end
  end
  return vim.tbl_map(function(id)
    local title = 'Eingang'
    for _, st in ipairs(todo.STATUS) do
      if st.id == id then
        title = st.title
      end
    end
    return { id = id, title = title, cards = by_column[id] }
  end, ids)
end

local function scratch_buf()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'todo_topics'
  vim.bo[buf].modifiable = false
  return buf
end

local actions = {}
local map_keys

local function open_windows(columns)
  local n = #columns
  local total = math.min(vim.o.columns - 2, n * 52)
  local width = math.max(12, math.floor(total / n) - 2)
  local height = math.max(8, vim.o.lines - 8)
  local left = math.max(0, math.floor((vim.o.columns - n * (width + 2)) / 2))

  for i, col in ipairs(columns) do
    col.buf = scratch_buf()
    col.sel = 1
    col.win = vim.api.nvim_open_win(col.buf, false, {
      relative = 'editor',
      row = 1,
      col = left + (i - 1) * (width + 2),
      width = width,
      height = height,
      style = 'minimal',
      border = 'rounded',
      title = ' ' .. col.title .. ' ',
      title_pos = 'center',
    })
    vim.wo[col.win].wrap = false
    map_keys(col.buf)
    vim.api.nvim_create_autocmd('CursorMoved', {
      group = group,
      buffer = col.buf,
      callback = function()
        local row = vim.api.nvim_win_get_cursor(col.win)[1]
        for c, range in ipairs(col.ranges) do
          if row >= range[1] and row <= range[2] then
            col.sel = c
          end
        end
        draw_selection()
      end,
    })
  end
  state.cols = columns

  local help_buf = scratch_buf()
  local help_width = n * (width + 2) - 2
  local help_lines = wrap((HELP:gsub('  ', '  ·  ')), help_width, 3)
  vim.bo[help_buf].modifiable = true
  vim.api.nvim_buf_set_lines(help_buf, 0, -1, false, help_lines)
  vim.bo[help_buf].modifiable = false
  state.help = vim.api.nvim_open_win(help_buf, false, {
    relative = 'editor',
    row = height + 3,
    col = left,
    width = help_width,
    height = #help_lines,
    style = 'minimal',
    border = 'rounded',
    focusable = false,
  })
  vim.wo[state.help].winhighlight = 'Normal:TodoTopicsDim'

  -- close when focus goes to a normal window; pickers and inputs are floats and keep it open
  vim.api.nvim_create_autocmd('WinEnter', {
    group = group,
    callback = function()
      vim.defer_fn(function()
        if not is_open() then
          return
        end
        local current = vim.api.nvim_get_current_win()
        for i, col in ipairs(state.cols) do
          if col.win == current then
            state.focus = i
            draw_selection()
            return
          end
        end
        if vim.api.nvim_win_get_config(current).relative == '' then
          M.close()
        end
      end, 50)
    end,
  })
  for _, col in ipairs(columns) do
    vim.api.nvim_create_autocmd('WinClosed', {
      group = group,
      pattern = tostring(col.win),
      callback = vim.schedule_wrap(M.close),
    })
  end
end

--- Rebuild the board. follow: card key to select afterwards.
local function render(follow)
  local previous = {}
  for _, col in ipairs(state.cols) do
    previous[col.id] = col.sel
  end
  local focused = state.cols[state.focus] and state.cols[state.focus].id

  local columns = column_ids(collect_cards())
  local same = is_open() and #columns == #state.cols
  for i, col in ipairs(columns) do
    same = same and state.cols[i].id == col.id
  end
  if same then
    for i, col in ipairs(columns) do
      state.cols[i].cards = col.cards
    end
  else
    M.close()
    open_windows(columns)
  end

  local target
  for i, col in ipairs(state.cols) do
    col.sel = previous[col.id] or 1
    if col.id == focused then
      target = i
    end
  end
  for i, col in ipairs(state.cols) do
    for c, card in ipairs(col.cards) do
      if card_key(card) == follow then
        col.sel, target = c, i
      end
    end
    draw_column(col)
    local count = ' ' .. col.title .. ' (' .. #col.cards .. ') '
    local title_hl = col.id == 'inbox' and 'TodoTopicsInbox' or 'TodoTopicsHeader'
    vim.api.nvim_win_set_config(col.win, { title = { { count, title_hl } }, title_pos = 'center' })
  end
  if not target then -- first column that has something in it
    for i = #state.cols, 1, -1 do
      if #state.cols[i].cards > 0 then
        target = i
      end
    end
  end
  focus(target or 1)
end

-- ── Actions ──────────────────────────────────────────────────────────────────

local function selected()
  local col = state.cols[state.focus]
  return col and col.cards[col.sel]
end

local function refresh(follow)
  if is_open() then
    render(follow)
  end
end

local function set_status(card, id)
  todo.set_status(card.source.path, card.task, id, function()
    refresh(card_key(card))
  end)
end

--- Move the selected card one status to the left or right.
local function shift(step)
  local card = selected()
  if not card then
    return
  end
  if card.source.inbox and card.task.status ~= 'done' then
    vim.notify('todo_topics: erst mit m in einen Ordner verschieben', vim.log.levels.INFO)
    return
  end
  for i, st in ipairs(todo.STATUS) do
    if st.id == card.task.status and todo.STATUS[i + step] then
      set_status(card, todo.STATUS[i + step].id)
      return
    end
  end
end

local function on_card(fn)
  return function()
    local card = selected()
    if card then
      fn(card)
    end
  end
end

local function leave()
  M.close()
  if state.prev_win and vim.api.nvim_win_is_valid(state.prev_win) then
    vim.api.nvim_set_current_win(state.prev_win)
  end
end

actions.jump = on_card(function(card)
  leave()
  local buf = todo.open_buf(card.source.path)
  if not buf then
    return
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(win) == buf then
      vim.api.nvim_set_current_win(win)
      break
    end
  end
  vim.cmd.buffer(buf)
  vim.api.nvim_win_set_cursor(0, { math.min(card.task.line, vim.api.nvim_buf_line_count(buf)), 0 })
  vim.cmd 'normal! zvzz'
end)

actions.done = on_card(function(card)
  set_status(card, card.task.status == 'done' and 'backlog' or 'done')
end)

actions.waiting = on_card(function(card)
  set_status(card, 'waiting')
end)

actions.important = on_card(function(card)
  todo.toggle_important(card.source.path, card.task, function()
    refresh(card_key(card))
  end)
end)

actions.move = on_card(function(card)
  todo.move_task(card.source.path, card.task.line, function()
    refresh()
  end)
end)

--- New task: pick the folder (or the inbox) first, then enter the title. The status is the one of
--- the focused column; tasks in the inbox always show up in the Eingang column.
function actions.add()
  local col = state.cols[state.focus]
  local status = col.id == 'inbox' and 'backlog' or col.id

  todo.pick_folder({ prompt = 'Neue Aufgabe in: ', inbox = true }, function(src)
    vim.ui.input({ prompt = 'Neue Aufgabe in ' .. src.label .. ': ' }, function(text)
      if not text or text:match '^%s*$' then
        return
      end
      todo.add_task(src.path, text, status, function(title)
        refresh(src.path .. ':' .. title)
      end)
    end)
  end)
end

actions.dir = on_card(function(card)
  leave()
  todo.open_dir(card.source.dir)
end)

actions.notes = on_card(function(card)
  leave()
  todo.open_notes(card.source)
end)

--- Toggle between all folders and the folder of the selected card.
function actions.filter()
  local card = selected()
  local follow = card and card_key(card)
  if state.filter then
    state.filter = nil
  elseif card and not card.source.inbox then
    state.filter = card.source.dir
  else
    return
  end
  render(follow)
end

function map_keys(buf)
  local function map(lhs, fn)
    vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  local function step_card(step)
    return function()
      local col = state.cols[state.focus]
      col.sel = col.sel + step * vim.v.count1
      draw_selection()
    end
  end
  local function step_column(step)
    return function()
      focus(state.focus + step)
    end
  end
  map('j', step_card(1))
  map('k', step_card(-1))
  map('h', step_column(-1))
  map('l', step_column(1))
  map('<Tab>', step_column(1))
  map('<S-Tab>', step_column(-1))
  map('H', function()
    shift(-1)
  end)
  map('L', function()
    shift(1)
  end)
  map('a', actions.add)
  map('x', actions.done)
  map('w', actions.waiting)
  map('i', actions.important)
  map('m', actions.move)
  map('f', actions.filter)
  map('d', function()
    state.show_done = not state.show_done
    local card = selected()
    render(card and card_key(card))
  end)
  map('<CR>', actions.jump)
  map('o', actions.dir)
  map('n', actions.notes)
  map('r', function()
    local card = selected()
    render(card and card_key(card))
  end)
  map('q', leave)
  map('<Esc>', leave)
end

--- opts.dir: only show this folder (and its sub folders).
function M.open(opts)
  if not is_open() then
    state.prev_win = vim.api.nvim_get_current_win()
    state.cols, state.focus = {}, 1
  end
  state.filter = opts and opts.dir or nil
  render()
end

return M
