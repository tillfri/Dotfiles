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
  end,
}
