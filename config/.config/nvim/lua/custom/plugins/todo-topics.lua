-- todo-topics.lua
-- Lazy.nvim spec for the todo_topics local plugin.
-- The implementation lives at lua/todo_topics.lua (already on the runtimepath).
--   <leader>ol  Kanban-Board, alle Ordner
--   <leader>of  Kanban-Board, nur der Ordner der aktuellen Datei
--   <leader>om / os / oi  in einer TODO.md: Aufgabe unter dem Cursor verschieben / Status / wichtig
--   Aufgaben unter "# TODOs" in $TODO_NOTE gelten als zugeordnet und dürfen dort bleiben
--   :TodoOverview [toggle|on|off]  virtuelle Übersicht oben im zentralen TODO.md

return {
  dir = vim.fn.stdpath 'config',
  name = 'todo-topics',
  lazy = false,
  config = function()
    local todo = require 'todo_topics'
    todo.setup {
      root = vim.env.TODO_ROOT or '~/todo',
      file = vim.env.TODO_NOTE or '~/todo/TODO.md',
    }
    vim.keymap.set('n', '<leader>ol', todo.open_tasks, { desc = 'Todo: Board, a[l]le Ordner' })
    vim.keymap.set('n', '<leader>of', todo.open_local_tasks, { desc = 'Todo: Board, aktueller [f]older' })
    -- due_calendar is set up here and not in a spec of its own: lazy.nvim keeps only
    -- one of two specs that share the same `dir`.
    local cal = require('due_calendar')
    cal.setup()

    -- <leader>ca  →  open calendar in normal mode; inserts date at cursor
    vim.keymap.set('n', '<leader>ca', function()
      cal.open({ mode = 'insert' })
    end, { noremap = true, silent = true, desc = '[C]alendar: pick d[a]te' })

    -- Auto-trigger: open calendar when "due:" is typed in a markdown file.
    -- InsertCharPre fires exactly once per keystroke, before the char is inserted.
    -- We check for ':' after "due", then pass orig_col = col+1 so the insertion
    -- point lands after the ':' that is about to be committed.
    vim.api.nvim_create_autocmd('InsertCharPre', {
      pattern  = '*.md',
      callback = function()
        if vim.v.char ~= ':' then return end

        local col    = vim.api.nvim_win_get_cursor(0)[2]
        local line   = vim.api.nvim_get_current_line()
        local before = line:sub(1, col) -- text before the cursor (colon not yet in)
        local after  = line:sub(col + 1)

        -- Only trigger when we're completing "due:" at end of meaningful content
        if before:match('due$') and after:match('^%s*$') then
          cal.open({ mode = 'due', orig_col = col + 1 })
        end
      end,
    })
  end,
}
