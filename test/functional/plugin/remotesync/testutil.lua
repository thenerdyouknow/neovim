-- Two Nvims, "local" and "remote", joined by a link which can be slowed down, frozen or cut.

local t = require('test.testutil')
local n = require('test.functional.testnvim')()

local eq, ok, retry = t.eq, t.ok, t.retry

local M = {}

--- Runs in the Nvim that hosts the link.
---
--- @param link_addr string
--- @param remote_addr string
local function start_link(link_addr, remote_addr)
  local link = { delay = 0, jitter = 0, frozen = false, refuse = false, held = {}, moving = 0 }
  local conns = {} --- @type uv.uv_pipe_t[][]
  _G.link = link

  local function close(conn)
    for _, pipe in ipairs(conn) do
      if not pipe:is_closing() then
        pipe:close()
      end
    end
  end

  local function deliver(dir, data)
    link.moving = link.moving + 1
    vim.uv.update_time()
    local now = vim.uv.now()
    -- Never earlier than the previous chunk. Timers with the same due time fire in start order.
    dir.due = math.max(dir.due, now + link.delay + math.random(0, link.jitter))
    local timer = assert(vim.uv.new_timer())
    timer:start(dir.due - now, 0, function()
      timer:close()
      link.moving = link.moving - 1
      if data == nil then
        close(dir.conn)
      elseif not dir.to:is_closing() then
        dir.to:write(data)
      end
    end)
  end

  local function relay(conn, from, to)
    local dir = { conn = conn, to = to, due = 0 }
    from:read_start(function(_, data)
      if link.frozen then
        table.insert(link.held, { dir, data })
      else
        deliver(dir, data)
      end
    end)
  end

  local proxy = assert(vim.uv.new_pipe())
  assert(proxy:bind(link_addr))
  proxy:listen(8, function()
    local client, server = assert(vim.uv.new_pipe()), assert(vim.uv.new_pipe())
    proxy:accept(client)
    if link.refuse then
      return close({ client, server })
    end
    server:connect(remote_addr, function(err)
      assert(not err, err)
      local conn = { client, server }
      table.insert(conns, conn)
      relay(conn, client, server)
      relay(conn, server, client)
    end)
  end)

  function link.thaw()
    link.frozen = false
    local held = link.held
    link.held = {}
    for _, item in ipairs(held) do
      deliver(item[1], item[2])
    end
  end

  function link.cut()
    link.held = {}
    vim.iter(conns):each(close)
    conns = {}
  end
end

--- @class test.remotesync.Env
--- @field addr string Address the local Nvim connects to: the link.
--- @field remote_addr string Address of the remote Nvim itself.
--- @field link_session test.Session
--- @field near test.Session
--- @field far test.Session
local Env = {}
Env.__index = Env

--- Starts both Nvims and the link. Until told otherwise, `n.exec_lua`, `n.feed`, `n.api` etc. act on
--- the local Nvim.
---
--- @return test.remotesync.Env
function M.start()
  local env = setmetatable({}, Env)
  env.link_session = n.clear()
  env.addr, env.remote_addr = n.new_pipename(), n.new_pipename()
  env:start_remote()
  n.set_session(env.link_session)
  n.exec_lua(start_link, env.addr, env.remote_addr)
  env.near = n.new_session(true)
  n.set_session(env.near)
  n.exec_lua(function()
    _G.messages = {}
    vim.notify = function(msg) ---@diagnostic disable-line: duplicate-set-field
      table.insert(_G.messages, msg)
    end
  end)
  return env
end

--- Starts the remote Nvim, or replaces it with a new one at the same address.
function Env:start_remote()
  if self.far then
    self.far:close()
  end
  self.far = n.new_session(true, { args = { '--listen', self.remote_addr } })
  eq(true, (self.far:request('nvim_eval', '1')))
  if self.near then
    n.set_session(self.near)
  end
end

--- Closes both Nvims and the link. Use in `after_each`.
function Env:stop()
  self.near:close()
  self.far:close()
  self.link_session:close()
end

--- Calls `fn` with `n.exec_lua`, `n.feed`, `n.api` etc. acting on the remote Nvim.
---
--- @generic T
--- @param fn fun(): T
--- @return T
function Env:on_remote(fn)
  n.set_session(self.far)
  local result = { pcall(fn) }
  n.set_session(self.near)
  assert(result[1], result[2])
  return result[2]
end

--- Changes the link: `delay` and `jitter` in ms one way, `frozen`, `refuse` (new connections).
---
--- @param opts { delay?: integer, jitter?: integer, frozen?: boolean, refuse?: boolean }
function Env:set_link(opts)
  n.set_session(self.link_session)
  n.exec_lua(function(o)
    if o.frozen == false then
      _G.link.thaw()
    end
    for k, v in pairs(o) do
      _G.link[k] = v
    end
  end, opts)
  n.set_session(self.near)
end

--- Cuts all connections. New ones are still possible, see `refuse`.
function Env:cut_link()
  n.set_session(self.link_session)
  n.exec_lua('_G.link.cut()')
  n.set_session(self.near)
end

--- @return integer count Messages in transit or held back.
function Env:in_transit()
  n.set_session(self.link_session)
  local count = n.exec_lua('return _G.link.moving + #_G.link.held')
  n.set_session(self.near)
  return count
end

--- Opens `path` of the remote in the local Nvim, waits for the result.
---
--- @param path string
--- @param addr? string
--- @return string? err
--- @return integer? buf
function Env:try_open(path, addr)
  return unpack(
    n.exec_lua(function(a, p)
      local result
      require('nvim.remotesync').open(a, p, function(err, buf)
        assert(not result, 'callback called twice')
        result = { err or vim.NIL, buf }
      end)
      assert(not result, 'open() must not block')
      vim.wait(5000, function()
        return result ~= nil
      end)
      return assert(result, 'callback not called')
    end, addr or self.addr, path),
    1,
    2
  )
end

--- Like |try_open()|, but fails the test on error.
---
--- @param path string
--- @return integer buf
function Env:open(path)
  local err, buf = self:try_open(path)
  eq(vim.NIL, err)
  return assert(buf)
end

--- @return string[]
function Env:local_lines()
  return n.api.nvim_buf_get_lines(0, 0, -1, true)
end

--- @param path string
--- @return string[]
function Env:remote_lines(path)
  return self:on_remote(function()
    return n.exec_lua(function(p)
      return vim.api.nvim_buf_get_lines(vim.fn.bufnr(p), 0, -1, true)
    end, path)
  end)
end

--- Waits until nothing is in transit and both copies are the same (and equal to `lines`, if given).
---
--- @param path string
--- @param lines? string[]
function Env:expect_synced(path, lines)
  retry(nil, nil, function()
    local remote = self:remote_lines(path)
    eq(0, self:in_transit())
    eq(self:local_lines(), remote)
    if lines then
      eq(lines, remote)
    end
  end)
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
