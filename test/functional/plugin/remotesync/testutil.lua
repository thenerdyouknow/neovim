-- Two Nvims, "local" and "remote", joined by a link which can be frozen or cut.

local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local eq, ok, retry = t.eq, t.ok, t.retry

local M = {}

--- Runs in the Nvim that hosts the link.
---
--- @param link_addr string
--- @param remote_addr string
local function start_link(link_addr, remote_addr)
  --- @type { frozen: boolean, refuse: boolean, held: { to: uv.uv_pipe_t, data: string }[] }
  local link = { frozen = false, refuse = false, held = {} }
  local pipes = {} --- @type uv.uv_pipe_t[]
  _G.link = link

  local function close(...)
    for _, pipe in ipairs({ ... }) do
      if not pipe:is_closing() then
        pipe:close()
      end
    end
  end

  local function relay(from, to)
    table.insert(pipes, from)
    from:read_start(function(_, data)
      if not data then
        close(from, to)
      elseif link.frozen then
        table.insert(link.held, { to = to, data = data })
      else
        to:write(data)
      end
    end)
  end

  local proxy = assert(vim.uv.new_pipe())
  assert(proxy:bind(link_addr))
  proxy:listen(8, function()
    local client, server = assert(vim.uv.new_pipe()), assert(vim.uv.new_pipe())
    proxy:accept(client)
    if link.refuse then
      return close(client, server)
    end
    server:connect(remote_addr, function(err)
      if err then
        return close(client, server)
      end
      relay(client, server)
      relay(server, client)
    end)
  end)

  --- @param opts { frozen?: boolean, refuse?: boolean }
  function link.set(opts)
    for name, value in pairs(opts) do
      link[name] = value
    end
    if not link.frozen then
      for _, chunk in ipairs(link.held) do
        chunk.to:write(chunk.data)
      end
      link.held = {}
    end
  end

  function link.cut()
    link.held = {}
    close(unpack(pipes))
    pipes = {}
  end
end

--- @class test.remotesync.Env
--- @field addr string Address the local Nvim connects to: the link.
--- @field remote_addr string Address of the remote Nvim itself.
--- @field link_session test.Session
--- @field local_session test.Session
--- @field remote_session test.Session
local Env = {}
Env.__index = Env

--- Starts both Nvims and the link. `n.exec_lua`, `n.feed`, `n.api` etc. act on the local Nvim,
--- except inside `Env:on()`.
---
--- @return test.remotesync.Env
function M.start()
  local env = setmetatable({}, Env)
  env.link_session = n.clear()
  env.addr, env.remote_addr = n.new_pipename(), n.new_pipename()
  env.remote_session = n.new_session(true, { args = { '--listen', env.remote_addr } })
  eq(true, (env.remote_session:request('nvim_eval', '1')))
  n.set_session(env.link_session)
  n.exec_lua(start_link, env.addr, env.remote_addr)
  env.local_session = n.new_session(true)
  n.set_session(env.local_session)
  n.exec_lua(function()
    _G.messages = {}
    vim.notify = function(msg) ---@diagnostic disable-line: duplicate-set-field
      table.insert(_G.messages, msg)
    end
  end)
  return env
end

--- Closes both Nvims and the link. Use in `after_each`.
function Env:stop()
  self.local_session:close()
  self.remote_session:close()
  self.link_session:close()
end

--- Calls `fn` with `n.exec_lua`, `n.feed`, `n.api` etc. acting on the Nvim of `session`.
---
--- @generic T
--- @param session test.Session
--- @param fn fun(): T
--- @return T
function Env:on(session, fn)
  n.set_session(session)
  local passed, result = pcall(fn)
  n.set_session(self.local_session)
  assert(passed, result)
  return result
end

--- Calls `fn` with `n.exec_lua`, `n.feed`, `n.api` etc. acting on the remote Nvim.
---
--- @generic T
--- @param fn fun(): T
--- @return T
function Env:on_remote(fn)
  return self:on(self.remote_session, fn)
end

--- Changes the link: `frozen` holds all data back, `refuse` closes new connections.
---
--- @param opts { frozen?: boolean, refuse?: boolean }
function Env:set_link(opts)
  self:on(self.link_session, function()
    n.exec_lua('_G.link.set(...)', opts)
  end)
end

--- Cuts all connections. New ones are still possible.
function Env:cut_link()
  self:on(self.link_session, function()
    n.exec_lua('_G.link.cut()')
  end)
end

--- @return integer count Chunks of data held back by a frozen link.
function Env:held()
  return self:on(self.link_session, function()
    return n.exec_lua('return #_G.link.held')
  end)
end

--- Opens `path` of the remote in the local Nvim and waits for it.
---
--- @param path string
--- @return integer buf
function Env:open(path)
  return n.exec_lua(function(addr, p)
    local calls = {} --- @type { err: string?, buf: integer? }[]
    require('nvim.remotesync').open(addr, p, function(err, buf)
      table.insert(calls, { err = err, buf = buf })
    end)
    assert(#calls == 0, 'open() must not block')
    vim.wait(5000, function()
      return #calls > 0
    end)
    assert(#calls == 1, 'callback must be called once')
    return assert(calls[1].buf, calls[1].err)
  end, self.addr, path)
end

--- @return string[]
function Env:local_lines()
  return n.buf_lines(0)
end

--- @return string[] messages What the user was told by `vim.notify()` since the last call.
function Env:messages()
  return n.exec_lua(function()
    local messages = _G.messages
    _G.messages = {}
    return messages
  end)
end

--- Waits for exactly one message, and checks that it matches `pattern`.
---
--- @param pattern string
function Env:expect_message(pattern)
  local seen = {} --- @type string[]
  retry(nil, nil, function()
    vim.list_extend(seen, self:messages())
    ok(#seen > 0, 'a message', seen)
  end)
  eq(1, #seen, vim.inspect(seen))
  t.matches(pattern, seen[1])
end

return M
