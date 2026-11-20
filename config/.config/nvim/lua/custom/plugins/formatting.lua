-- Format on save
return {
  'stevearc/conform.nvim',
  event = { 'BufWritePre' },
  cmd = { 'ConformInfo' },
  init = function()
    -- prettierd spawns one daemon per cwd; a cold start can exceed the
    -- format_on_save timeout, so warm it up in the background on open.
    vim.api.nvim_create_autocmd('FileType', {
      group = vim.api.nvim_create_augroup('prettierd_warmup', { clear = true }),
      pattern = { 'html', 'json', 'yaml', 'markdown' },
      callback = function(args)
        local info = require('conform').get_formatter_info('prettierd', args.buf)
        if info.available then
          vim.system({ info.command, 'start' }, { cwd = info.cwd })
        end
      end,
    })
  end,
  ---@module 'conform'
  ---@type conform.setupOpts
  opts = {
    formatters_by_ft = {
      lua = { 'stylua' },
      python = { 'ruff_organize_imports', 'ruff_format' },
      html = { 'prettierd' },
      json = { 'prettierd' },
      yaml = { 'prettierd' },
      markdown = { 'prettierd' },
      sh = { 'shfmt' },
      bash = { 'shfmt' },
      terraform = { 'terraform_fmt' },
      hcl = { 'terraform_fmt' },
    },
    default_format_opts = {
      lsp_format = 'fallback',
    },
    format_on_save = function(bufnr)
      if vim.bo[bufnr].filetype == 'c' then
        return
      end
      return {
        timeout_ms = 1500,
        lsp_format = 'fallback',
      }
    end,
    formatters = {
      shfmt = {
        append_args = { '-i', '4' },
      },
    },
  },
}
