-- Kanban board for todo_topics: one floating window per column.
-- Columns: Eingang (unsorted), Backlog, Als nächstes, In Arbeit, Wartet, Erledigt (toggle with d).
-- A card is a TODO.md file (a project); its column is derived from its tasks:
--   any task in progress → In Arbeit, else any task next → Als nächstes, else every open task
--   waiting → Wartet, else open tasks → Backlog, else Erledigt.
-- The card is named after its folder (<Topic>/<Sub>). za / zo / zc unfold it: all its tasks,
-- nested and grouped by the headings of the file.
-- Tasks in the inbox (Eingang) are not sorted into a file yet, so each of them is a card of its own.
-- Tasks in the "# TODOs" section of the inbox file are assigned: each is a card of its own too,
-- in the column of its status.

local todo = require 'todo_topics'

local M = {}

local ns = vim.api.nvim_create_namespace 'todo_topics_board'
local HELP = ' h/l Spalte  za auf/zu  zR/zM alle  H/L Status ←→  a neu  x erledigt  w wartet  i wichtig  m verschieben  f Thema  d Erledigte  <CR> Datei  o Ordner  n notes  q zu '
local TITLE_LINES = 3
local BAR_CELLS = 6

local STATUS_BY_ID = {}
for _, st in ipairs(todo.STATUS) do
  STATUS_BY_ID[st.id] = st
end

-- expanded: TODO.md path → true. Kept across renders and across openings of the board.
local state = { cols = {}, focus = 1, show_done = false, filter = nil, prev_win = nil, help = nil, expanded = {} }

local group = vim.api.nvim_create_augroup('todo_topics_board', { clear = true })

-- ── Cards ────────────────────────────────────────────────────────────────────

--- Key of a card or of a selectable row (a task in an unfolded card). A project card has no task.
local function card_key(item)
  return item.source.path .. ':' .. (item.task and item.task.title or '')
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
  return not src.inbox and not src.assigned and (src.dir == state.filter or vim.startswith(src.dir, state.filter .. '/'))
end

--- One card for a whole TODO.md. The column follows from the tasks, see the header of this file.
local function project_card(src, order)
  local counts = { backlog = 0, next = 0, progress = 0, waiting = 0, done = 0 }
  local today = os.date '%Y-%m-%d'
  local card = { source = src, project = true, order = order, open = 0, total = 0, overdue = 0, important = false }

  local function walk(tasks)
    for _, task in ipairs(tasks) do
      counts[task.status] = counts[task.status] + 1
      card.total = card.total + 1
      if task.status ~= 'done' then
        card.open = card.open + 1
        card.important = card.important or task.important
        if task.due then
          card.due = (not card.due or task.due < card.due) and task.due or card.due
          card.overdue = card.overdue + (task.due < today and 1 or 0)
        end
        if task.status == 'waiting' and task.since then
          card.since = (not card.since or task.since < card.since) and task.since or card.since
        end
      end
      walk(task.children)
    end
  end
  walk(src.tasks)

  card.counts = counts
  card.title = src.name
  if card.open == 0 then
    card.column = 'done'
  elseif counts.progress > 0 then
    card.column = 'progress'
  elseif counts.next > 0 then
    card.column = 'next'
  elseif counts.waiting == card.open then
    card.column = 'waiting'
  else
    card.column = 'backlog'
  end
  return card
end

--- column id → sorted cards
local function collect_cards()
  local by_column = { inbox = {} }
  for _, st in ipairs(todo.STATUS) do
    by_column[st.id] = {}
  end
  local order = 0

  -- inbox and "# TODOs": every task is a card of its own; a subtask too once it is next /
  -- in progress / waiting, or when it is still open although its parent is done.
  -- Open inbox cards are unsorted (Eingang), the others go into the column of their status.
  local function walk(tasks, src, parent)
    for _, task in ipairs(tasks) do
      local own = not parent
        or task.status == 'next'
        or task.status == 'progress'
        or task.status == 'waiting'
        or (parent.status == 'done' and task.status ~= 'done')
      if own then
        order = order + 1
        local column = src.inbox and task.status ~= 'done' and 'inbox' or task.status
        table.insert(by_column[column], {
          source = src,
          task = task,
          parent = parent,
          order = order,
          important = task.important,
          due = task.due,
          since = task.since,
        })
      end
      walk(task.children, src, task)
    end
  end

  for _, src in ipairs(todo.collect()) do
    if in_filter(src) then
      if src.inbox or src.assigned then
        walk(src.tasks, src, nil)
      elseif #src.tasks > 0 then
        order = order + 1
        local card = project_card(src, order)
        table.insert(by_column[card.column], card)
      end
    end
  end

  -- important first, then due date, then longest waiting, then file order
  for _, cards in pairs(by_column) do
    table.sort(cards, function(a, b)
      if a.important ~= b.important then
        return a.important
      end
      if a.due ~= b.due then
        return (a.due or '9999') < (b.due or '9999')
      end
      if a.since ~= b.since then
        return (a.since or '9999') < (b.since or '9999')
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

local function date_chunk(date)
  local today = os.date '%Y-%m-%d'
  local hl = date < today and 'TodoTopicsOverdue' or date == today and 'TodoTopicsToday' or 'TodoTopicsDue'
  return { 'fällig ' .. date:sub(9, 10) .. '.' .. date:sub(6, 7) .. '.', hl }
end

--- Label of the folder a card comes from, relative to the folder filter. nil when it adds nothing.
local function folder_label(src, width)
  if src.inbox or src.assigned or src.dir == state.filter then
    return nil
  end
  if state.filter and src.parent and src.parent.dir == state.filter then
    return src.name
  end
  return vim.fn.strdisplaywidth(src.label) > width and src.name or src.label
end

--- Dim lines below the title of an inbox card, as lists of { text, hl }.
local function meta_chunks(card, width)
  local task = card.task
  local out = {}
  if task.status == 'waiting' then
    local who = task.waiting_on and ('@' .. task.waiting_on) or 'wartet'
    local age = task.since and (' seit %dd'):format(days_since(task.since)) or ''
    table.insert(out, { { who .. age, 'TodoTopicsWaiting' } })
  end
  local info = {}
  local label = folder_label(card.source, width)
  if label then
    table.insert(info, { label, 'TodoTopicsDim' })
  end
  if task.due then
    table.insert(info, date_chunk(task.due))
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

--- All open tasks of a file, depth first.
local function open_tasks(tasks, out)
  for _, task in ipairs(tasks) do
    if task.status ~= 'done' then
      table.insert(out, task)
    end
    open_tasks(task.children, out)
  end
  return out
end

--- The tasks worth a glance on a folded card: in progress, overdue, next, important (at most n).
local function focus_tasks(card, n)
  local today = os.date '%Y-%m-%d'
  local open = open_tasks(card.source.tasks, {})
  local rules = {
    function(t) return t.status == 'progress' end,
    function(t) return t.due and t.due < today end,
    function(t) return t.status == 'next' end,
    function(t) return t.important end,
  }
  local out, seen = {}, {}
  for _, rule in ipairs(rules) do
    for _, task in ipairs(open) do
      if #out < n and not seen[task] and rule(task) then
        seen[task] = true
        table.insert(out, task)
      end
    end
  end
  return out
end

--- Line of the TODO.md to jump to: the first task in progress, else next, else any open one.
local function jump_line(item)
  if item.task then
    return item.task.line
  end
  local open = open_tasks(item.source.tasks, {})
  for _, id in ipairs { 'progress', 'next' } do
    for _, task in ipairs(open) do
      if task.status == id then
        return task.line
      end
    end
  end
  return open[1] and open[1].line or 1
end

--- Dim lines below the title of a project card.
local function project_chunks(card, width)
  local out = {}
  -- the card is named after its folder, so only the topic above it is left to show
  local src = card.source
  local label = src.parent and src.dir ~= state.filter and src.parent.dir ~= state.filter and src.parent.label or nil
  if label then
    table.insert(out, { { label, 'TodoTopicsDim' } })
  end

  local info = {}
  if card.overdue > 0 then
    table.insert(info, { ('%d überfällig'):format(card.overdue), 'TodoTopicsOverdue' })
  elseif card.due then
    table.insert(info, date_chunk(card.due))
  end
  local done = card.total - card.open
  local filled = math.floor(done / card.total * BAR_CELLS + 0.5)
  table.insert(info, {
    ('%d/%d %s%s'):format(done, card.total, ('▰'):rep(filled), ('▱'):rep(BAR_CELLS - filled)),
    'TodoTopicsDim',
  })
  table.insert(out, info)

  local waiting = card.counts.waiting
  if waiting > 0 then
    local names, oldest, seen = {}, nil, {}
    for _, task in ipairs(open_tasks(card.source.tasks, {})) do
      if task.status == 'waiting' then
        if task.waiting_on and not seen[task.waiting_on] then
          seen[task.waiting_on] = true
          table.insert(names, '@' .. task.waiting_on)
        end
        oldest = task.since and (not oldest or task.since < oldest) and task.since or oldest
      end
    end
    local text = waiting == 1 and 'wartet' or (waiting .. ' warten')
    if #names > 0 then
      text = text .. ' auf ' .. table.concat(names, ', ')
    end
    if oldest then
      text = text .. (' seit %dd'):format(days_since(oldest))
    end
    table.insert(out, { { text, 'TodoTopicsWaiting' } })
  end
  return out
end

local function draw_column(col)
  local width = vim.api.nvim_win_get_width(col.win)
  local lines, marks = {}, {}
  col.items, col.ranges = {}, {}

  --- spans: { from, to, hl } byte offsets in text
  local function add(text, spans)
    table.insert(lines, text)
    for _, span in ipairs(spans or {}) do
      table.insert(marks, { #lines - 1, span[1], span[2], span[3] })
    end
  end

  --- Chunks (lists of { text, hl }) as dim lines, chunks of one line joined by " · ".
  local function emit_chunks(pad, chunk_lines)
    local avail = width - vim.fn.strdisplaywidth(pad) - 1
    for _, chunks in ipairs(chunk_lines) do
      local line, spans = pad, {}
      for _, chunk in ipairs(chunks) do
        local piece = wrap(chunk[1], avail, 1)[1]
        if line ~= pad and vim.fn.strdisplaywidth(line .. ' · ' .. piece) > width - 1 then
          add(line, spans)
          line, spans = pad, {}
        end
        if line ~= pad then
          line = line .. ' · '
        end
        table.insert(spans, { #line, #line + #piece, chunk[2] })
        line = line .. piece
      end
      add(line, spans)
    end
  end

  --- Selectable rows own the lines first..last.
  local function item_range(item, first)
    item.first, item.last = first, #lines
    table.insert(col.items, item)
    col.ranges[#col.items] = { first, #lines }
  end

  --- Wrapped title with a prefix that is only used on the first line, continuation lines are indented.
  local function emit_title(prefix, text, hl, max, important)
    local pad = (' '):rep(vim.fn.strdisplaywidth(prefix))
    for n, piece in ipairs(wrap(text, width - vim.fn.strdisplaywidth(prefix) - 1, max)) do
      local head = n == 1 and prefix or pad
      local spans = {}
      if hl then
        table.insert(spans, { 0, #head + #piece, hl })
      end
      if n == 1 and important then
        table.insert(spans, { #head, #head + 1, 'TodoTopicsImportant' })
      end
      add(head .. piece, spans)
    end
  end

  local function draw_task_card(card)
    local first = #lines + 1
    local task = card.task
    local hl = col.id == 'inbox' and 'TodoTopicsInbox' or task.status == 'done' and 'TodoTopicsDone' or nil
    emit_title(' ', (task.important and '! ' or '') .. task.title, hl, TITLE_LINES, task.important)
    emit_chunks(' ', meta_chunks(card, width - 2))
    item_range({ source = card.source, task = task, parent = card.parent, card = card }, first)
  end

  --- Tasks of an unfolded card: nested, grouped by the headings of the file.
  local function draw_tasks(card, tasks, depth, parent, state_)
    for _, task in ipairs(tasks) do
      local heading = task.heading
      local doc_title = heading and (heading:lower():match '^todo%f[%W]' or heading == card.source.name)
      if depth == 0 and heading and not doc_title and heading ~= state_.heading then
        state_.heading = heading
        add('')
        emit_title(' ── ', heading, 'TodoTopicsTopic', 2)
      end
      local st = STATUS_BY_ID[task.status]
      local done = task.status == 'done'
      local lead = (' '):rep(1 + 2 * depth)
      local prefix = lead .. st.icon
      local first = #lines + 1
      local pad = (' '):rep(vim.fn.strdisplaywidth(prefix))
      for n, piece in ipairs(wrap((task.important and '! ' or '') .. task.title, width - #pad - 1, TITLE_LINES)) do
        local head = n == 1 and prefix or pad
        local spans = {}
        if done then
          table.insert(spans, { 0, #head + #piece, 'TodoTopicsDone' })
        elseif n == 1 then
          table.insert(spans, { #lead, #prefix, st.hl })
        end
        if n == 1 and task.important then
          table.insert(spans, { #head, #head + 1, 'TodoTopicsImportant' })
        end
        add(head .. piece, spans)
      end
      if not done then
        local info = {}
        if task.status == 'waiting' then
          local who = task.waiting_on and ('@' .. task.waiting_on) or 'wartet'
          table.insert(info, { who .. (task.since and (' seit %dd'):format(days_since(task.since)) or ''), 'TodoTopicsWaiting' })
        end
        if task.due then
          table.insert(info, date_chunk(task.due))
        end
        if #info > 0 then
          emit_chunks(pad, { info })
        end
      end
      item_range({ source = card.source, task = task, parent = parent, card = card }, first)
      draw_tasks(card, task.children, depth + 1, task, state_)
    end
  end

  local function draw_project_card(card)
    local src = card.source
    local open = state.expanded[src.path]
    local first = #lines + 1
    local hl = col.id == 'done' and 'TodoTopicsDone' or nil
    emit_title(open and ' ▾ ' or ' ▸ ', (card.important and '! ' or '') .. card.title, hl, TITLE_LINES, card.important)
    emit_chunks('   ', project_chunks(card, width - 4))
    if not open then
      for _, task in ipairs(focus_tasks(card, 2)) do
        local st = STATUS_BY_ID[task.status]
        local text = wrap(st.icon .. task.title, width - 5, 1)[1]
        add('   ' .. text, { { 3, 3 + #st.icon, st.hl } })
      end
    end
    local head = { source = src, card = card, project = true }
    item_range(head, first)
    if open then
      draw_tasks(card, src.tasks, 0, nil, {})
    end
  end

  for _, card in ipairs(col.cards) do
    if card.project then
      draw_project_card(card)
    else
      draw_task_card(card)
    end
    add('')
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

--- Highlight the selected row of the focused column and scroll it into view.
local function draw_selection()
  for i, col in ipairs(state.cols) do
    vim.api.nvim_buf_clear_namespace(col.buf, selection_ns, 0, -1)
    col.sel = math.max(1, math.min(col.sel, #col.items))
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

--- Size of the columns for the current size of the editor.
local function geometry(n)
  local total = math.min(vim.o.columns - 2, n * 52)
  local width = math.max(12, math.floor(total / n) - 2)
  return {
    width = width,
    height = math.max(8, vim.o.lines - 8),
    left = math.max(0, math.floor((vim.o.columns - n * (width + 2)) / 2)),
  }
end

--- Fill the help buffer for the width of the columns; returns the placement of its window.
local function help_layout(buf, g, n)
  local width = n * (g.width + 2) - 2
  local lines = wrap((HELP:gsub('  ', '  ·  ')), width, 3)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  return { relative = 'editor', row = g.height + 3, col = g.left, width = width, height = #lines }
end

--- The editor was resized (terminal window, tmux/kitty pane): place the columns anew and redraw them,
--- the cards are wrapped to the width of their column.
local function relayout()
  if not is_open() then
    return
  end
  local n = #state.cols
  local g = geometry(n)
  for i, col in ipairs(state.cols) do
    vim.api.nvim_win_set_config(col.win, {
      relative = 'editor',
      row = 1,
      col = g.left + (i - 1) * (g.width + 2),
      width = g.width,
      height = g.height,
    })
  end
  vim.api.nvim_win_set_config(state.help, help_layout(vim.api.nvim_win_get_buf(state.help), g, n))
  for _, col in ipairs(state.cols) do
    draw_column(col)
    local range = col.ranges[math.max(1, math.min(col.sel, #col.items))]
    if range then
      vim.api.nvim_win_set_cursor(col.win, { range[1], 0 })
    end
  end
  draw_selection()
end

local function open_windows(columns)
  local n = #columns
  local g = geometry(n)
  local width, height, left = g.width, g.height, g.left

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
  state.help = vim.api.nvim_open_win(
    help_buf,
    false,
    vim.tbl_extend('force', help_layout(help_buf, g, n), { style = 'minimal', border = 'rounded', focusable = false })
  )
  vim.wo[state.help].winhighlight = 'Normal:TodoTopicsDim'

  vim.api.nvim_create_autocmd('VimResized', { group = group, callback = relayout })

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
    draw_column(col)
    for c, item in ipairs(col.items) do
      if follow and card_key(item) == follow then
        col.sel, target = c, i
      end
    end
    local count = ' ' .. col.title .. ' (' .. #col.cards .. ') '
    local title_hl = col.id == 'inbox' and 'TodoTopicsInbox' or 'TodoTopicsHeader'
    vim.api.nvim_win_set_config(col.win, { title = { { count, title_hl } }, title_pos = 'center' })
  end
  if not target then -- first column that has something in it
    for i = #state.cols, 1, -1 do
      if #state.cols[i].items > 0 then
        target = i
      end
    end
  end
  focus(target or 1)
end

-- ── Actions ──────────────────────────────────────────────────────────────────

--- The selected row: a card, or a task of an unfolded card (item.task; nil on a project card).
local function selected()
  local col = state.cols[state.focus]
  return col and col.items[col.sel]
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
  if not card.task then
    vim.notify('todo_topics: Karte mit za aufklappen und eine Aufgabe wählen', vim.log.levels.INFO)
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

--- Like on_card, but for actions on a single task: not available on a folded project card.
local function on_task(fn)
  return on_card(function(card)
    if not card.task then
      vim.notify('todo_topics: Karte mit za aufklappen und eine Aufgabe wählen', vim.log.levels.INFO)
      return
    end
    fn(card)
  end)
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
  vim.api.nvim_win_set_cursor(0, { math.min(jump_line(card), vim.api.nvim_buf_line_count(buf)), 0 })
  vim.cmd 'normal! zvzz'
end)

actions.done = on_task(function(card)
  set_status(card, card.task.status == 'done' and 'backlog' or 'done')
end)

actions.waiting = on_task(function(card)
  set_status(card, 'waiting')
end)

actions.important = on_task(function(card)
  todo.toggle_important(card.source.path, card.task, function()
    refresh(card_key(card))
  end)
end)

actions.move = on_task(function(card)
  todo.move_task(card.source.path, card.task.line, function()
    refresh()
  end)
end)

--- New task. On a project card it goes into that file, otherwise pick the folder (or the inbox)
--- first (A always picks). The status is the one of the focused column; tasks in the inbox always
--- show up in the Eingang column.
function actions.add(pick)
  local col = state.cols[state.focus]
  local item = selected()
  local status = col.id == 'inbox' and 'backlog' or col.id

  local function ask(src)
    vim.ui.input({ prompt = 'Neue Aufgabe in ' .. src.label .. ': ' }, function(text)
      if not text or text:match '^%s*$' then
        return
      end
      todo.add_task(src.path, text, status, function(title)
        if not src.inbox and not src.assigned then
          state.expanded[src.path] = true -- so the new task is visible and selected
        end
        refresh(src.path .. ':' .. title)
      end, src.assigned)
    end)
  end

  if pick ~= true and item and not item.source.inbox then
    if status == 'waiting' or status == 'done' then
      status = 'backlog'
    end
    ask(item.source)
    return
  end
  todo.pick_folder({ prompt = 'Neue Aufgabe in: ', inbox = true }, ask)
end

actions.dir = on_card(function(card)
  leave()
  todo.open_dir(card.source.dir)
end)

actions.notes = on_card(function(card)
  leave()
  todo.open_notes(card.source)
end)

--- Toggle between all folders and the topic (<Topic>) of the selected card.
function actions.filter()
  local card = selected()
  local follow = card and card_key(card)
  if state.filter then
    state.filter = nil
  elseif card and not card.source.inbox and not card.source.assigned then
    local src = card.source -- the whole topic: a single project card would be a pointless filter
    state.filter = src.parent and src.parent.dir or src.dir
  else
    return
  end
  render(follow)
end

--- Fold the card of the selected row. mode: 'toggle' | 'open' | 'close'.
local function fold(mode)
  return function()
    local item = selected()
    if not item or item.source.inbox or item.source.assigned then
      return
    end
    local path = item.source.path
    local open = state.expanded[path] or false
    if mode == 'toggle' then
      open = not open
    else
      open = mode == 'open'
    end
    state.expanded[path] = open or nil
    render(open and card_key(item) or (path .. ':'))
  end
end

local function fold_all(open)
  return function()
    local item = selected()
    state.expanded = {}
    if open then
      for _, col in ipairs(state.cols) do
        for _, card in ipairs(col.cards) do
          if card.project then
            state.expanded[card.source.path] = true
          end
        end
      end
    end
    render(item and (open and card_key(item) or (item.source.path .. ':')))
  end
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
  map('A', function()
    actions.add(true)
  end)
  map('za', fold 'toggle')
  map('zo', fold 'open')
  map('zc', fold 'close')
  map('zR', fold_all(true))
  map('zM', fold_all(false))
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
