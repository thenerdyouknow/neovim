local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local exec_lua_in = require('test.functional.testnvim.exec_lua')

local M = {}

local remote --- @type test.Session
local addr --- @type string

-- On Windows new files would get "\r\n".
local unix = 'set fileformats=unix,dos'

--- Starts the local Nvim, and a second one as the remote. The test must close the remote. The other
--- functions use the remote started last.
---
--- @param plugins? boolean Start the local Nvim with its plugins, as a user does.
--- @return test.Session remote
--- @return string addr
function M.start(plugins)
  n.clear(plugins and { args_rm = { '-u' }, args = { '--clean', '--cmd', unix } } or {
    args = { '--cmd', unix },
  })
  addr = n.new_pipename()
  remote = n.new_session(true, { args = { '--cmd', unix, '--listen', addr } })
  t.eq(true, (remote:request('nvim_eval', '1'))) -- Wait until it listens.
  return remote, addr
end

--- Ends the remote, and starts a new one which listens on the same address.
---
--- @return test.Session remote
function M.restart()
  remote:close()
  local args = { '--cmd', unix, '--listen', addr }
  remote = n.new_session(true, { args = args })
  t.eq(true, (remote:request('nvim_eval', '1')))
  return remote
end

--- Cuts the connections to the remote, and waits until the local Nvim noticed.
function M.cut()
  M.on_remote(function()
    for _, chan in ipairs(vim.api.nvim_list_chans()) do
      if chan.stream == 'socket' then
        vim.fn.chanclose(chan.id)
      end
    end
  end)
  t.retry(nil, nil, function()
    t.eq({}, M.socket_chans())
  end)
end

--- Runs code in the remote, as `n.exec_lua()` does in the local Nvim.
function M.on_remote(fn, ...)
  return exec_lua_in(remote, 2, fn, ...)
end

--- Shows a remote buffer there, and runs a Vim command in it.
---
--- @param path string
--- @param cmd string
function M.on_remote_buf(path, cmd)
  M.on_remote(function(p, c)
    vim.cmd.buffer(vim.fn.bufnr(p))
    vim.cmd(c)
  end, path, cmd)
end

--- @param text string
--- @param ext? string
--- @return string path
function M.new_file(text, ext)
  local path = t.tmpname(false) .. (ext or '')
  t.write_file(path, text, true)
  return path
end

--- Opens a file of the remote in the local Nvim, and waits until it has asked the remote for
--- changes, as it does after entering a buffer. So a test can then change the remote.
---
--- @param path string
--- @return integer buf
function M.open(path)
  local buf = n.exec_lua(function(a, p)
    return require('nvim.remotesync').open(a, p)
  end, addr, path)
  n.api.nvim_eval('1') -- Answered after the check.
  return buf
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

--- Gets the text of a remote buffer, or an empty table if it is not loaded.
---
--- @param path string
--- @return string[]
function M.remote_lines(path)
  return M.on_remote(function(p)
    return vim.fn.bufloaded(p) == 1 and vim.api.nvim_buf_get_lines(vim.fn.bufnr(p), 0, -1, true)
      or {}
  end, path)
end

--- Gets 'changedtick' of a remote buffer.
---
--- @param path string
--- @return integer
function M.remote_tick(path)
  return M.on_remote(function(p)
    return vim.fn.getbufvar(p, 'changedtick')
  end, path)
end

--- Waits until the remote has handled every edit made so far. The local Nvim answers the first
--- request after the typed keys, and sends what they changed before it handles the next one. The
--- remote answers a request on the same connection only after those edits.
---
--- @param session? test.Session The Nvim which sent them, by default the local one.
function M.flush(session)
  session = session or n.get_session()
  for _, chan in ipairs(M.socket_chans(session)) do
    t.eq(true, (session:request('nvim_call_function', 'rpcrequest', { chan, 'nvim_eval', '1' })))
  end
end

local function is_frozen()
  local _, mode = remote:request('nvim_get_mode')
  return mode.blocking
end

--- Makes the remote wait for the second key of a command. Until then it handles no edits and no
--- requests from the local Nvim.
function M.freeze()
  remote:request('nvim_input', 'r')
  t.retry(nil, nil, function()
    t.eq(true, is_frozen())
  end)
end

function M.thaw()
  t.eq(true, is_frozen())
  remote:request('nvim_input', '<Esc>')
end

return M
