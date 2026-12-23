if vim.g.loaded_nvim_remotesync_plugin ~= nil then
  return
end
vim.g.loaded_nvim_remotesync_plugin = true

local api = vim.api
local nvim_on = require('vim._core.util').nvim_on
local group = api.nvim_create_augroup('nvim.remotesync', { clear = true })

nvim_on('BufReadCmd', group, {
  pattern = { 'remotesync://*', 'ssh://*' },
  desc = 'Read a file or directory of a remote Nvim',
}, function(ev)
  require('nvim.remotesync')._read(ev.buf, ev.match)
end)

-- For all remote names: |:write| to the name of another remote file must be refused.
nvim_on('BufWriteCmd', group, {
  pattern = { 'remotesync://*', 'ssh://*' },
  desc = 'Save a file of a remote Nvim',
}, function(ev)
  require('nvim.remotesync')._write(ev)
end)
