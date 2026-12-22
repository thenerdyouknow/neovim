local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local exec_lua_in = require('test.functional.testnvim.exec_lua')

local M = {}

local remote --- @type test.Session
local addr --- @type string

--- Starts the local Nvim, and a second one as the remote. The test must close the remote. The other
--- functions use the remote started last.
---
--- @return test.Session remote
--- @return string addr
function M.start()
  n.clear()
  addr = n.new_pipename()
  remote = n.new_session(true, { args = { '--listen', addr } })
  t.eq(true, (remote:request('nvim_eval', '1'))) -- Wait until it listens.
  return remote, addr
end

--- Runs code in the remote, as `n.exec_lua()` does in the local Nvim.
function M.on_remote(fn, ...)
  return exec_lua_in(remote, 2, fn, ...)
end

--- @param text string
--- @param ext? string
--- @return string path
function M.new_file(text, ext)
  local path = t.tmpname(false) .. (ext or '')
  t.write_file(path, text, true)
  return path
end

--- Opens a file of the remote in the local Nvim.
---
--- @param path string
--- @return integer buf
function M.open(path)
  return n.exec_lua(function(a, p)
    return require('nvim.remotesync').open(a, p)
  end, addr, path)
end

--- Gets the IDs of the open socket channels.
---
--- @param session? test.Session By default the local Nvim.
--- @return integer[]
function M.socket_chans(session)
  local ids = {} --- @type integer[]
  local _, chans = (session or n.get_session()):request('nvim_list_chans')
  for _, chan in ipairs(chans) do
    if chan.stream == 'socket' and not chan.internal then -- A terminal is internal.
      table.insert(ids, chan.id)
    end
  end
  table.sort(ids)
  return ids
end

return M
