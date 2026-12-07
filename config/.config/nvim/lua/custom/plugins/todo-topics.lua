-- todo-topics.lua
-- Lazy.nvim spec for the todo_topics local plugin.
-- The implementation lives at lua/todo_topics.lua (already on the runtimepath).
--   <leader>ol  Aufgaben-Float (überall)
--   <leader>om  in einer TODO.md: Aufgabe unter dem Cursor in einen Ordner verschieben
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
    vim.keymap.set('n', '<leader>ol', todo.open_tasks, { desc = 'Todo: Aufgaben [l]isten' })
  end,
}
