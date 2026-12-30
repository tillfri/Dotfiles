-- <leader>tm: render the current buffer (including unsaved changes) with pandoc and open it in Firefox
vim.keymap.set('n', '<leader>tm', function()
  local name = vim.api.nvim_buf_get_name(0)
  local dir = name ~= '' and vim.fs.dirname(name) or vim.fn.getcwd()
  local title = name ~= '' and vim.fs.basename(name) or 'Markdown preview'

  -- one output file per source file, so pressing the key again overwrites it
  local out_dir = vim.fn.stdpath 'cache' .. '/md-preview'
  vim.fn.mkdir(out_dir, 'p')
  local out = out_dir .. '/' .. vim.fn.sha256(name):sub(1, 12) .. '.html'

  local result = vim
    .system({
      'pandoc',
      '--from=gfm+tex_math_dollars+yaml_metadata_block+wikilinks_title_after_pipe',
      '--to=html5',
      '--standalone',
      '--embed-resources', -- inline images, since the output lives outside the source directory
      '--resource-path=' .. dir,
      '--mathml', -- Firefox renders MathML natively, so no network needed
      '--metadata=pagetitle:' .. title,
      '--output=' .. out,
    }, { stdin = vim.api.nvim_buf_get_lines(0, 0, -1, false), cwd = dir, text = true })
    :wait()

  if result.code ~= 0 then
    vim.notify('pandoc failed:\n' .. result.stderr, vim.log.levels.ERROR)
    return
  end
  vim.system({ 'firefox', out }, { detach = true })
end, { buffer = true, desc = '[M]arkdown [P]review in Firefox' })
