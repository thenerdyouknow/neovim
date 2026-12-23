--- Shows the diagnostics of a remote file in its local buffer. The remote sends them over a second
--- connection, because it may not call us over the first one. This side reads that connection
--- itself: it only decodes data, so nothing from the remote is run, and nothing waits. The messages
--- about language servers come over it too, for |nvim.remotesync.lsp|.

local api = vim.api
local nvim_on = require('vim._core.util').nvim_on

local M = {}

local watch_code = "require('nvim.remotesync.diagnostic')._remote_watch(...)"

--- One for all sources of the remote: names which it chooses must not make namespaces here, which
--- are never freed.
local ns = api.nvim_create_namespace('nvim.remotesync')

local log = vim.log.new({ name = 'remotesync' })

--- The second connection of a buffer.
---
--- @class (private) nvim.remotesync.diagnostic.Session
--- @field buf integer
--- @field chan integer The channel of the edits. When it closes, this ends too.
--- @field pipe uv.uv_pipe_t

local sessions = {} --- @type table<integer, nvim.remotesync.diagnostic.Session> By buffer.

--- @param session nvim.remotesync.diagnostic.Session
local function close(session)
  require('nvim.remotesync.lsp').detach(session.buf, session.chan)
  if not session.pipe:is_closing() then
    session.pipe:close()
  end
end

--- Closes the connection and removes what it has shown.
---
--- @param session nvim.remotesync.diagnostic.Session
local function stop(session)
  close(session)
  if api.nvim_buf_is_valid(session.buf) then
    vim.diagnostic.reset(ns, session.buf)
  end
end

--- @param session nvim.remotesync.diagnostic.Session
--- @param reason string
local function fail(session, reason)
  log.warn('no diagnostics or language servers:', reason)
  stop(session)
end

--- @param value any
--- @return integer position Zero if it is not a number.
local function to_position(value)
  -- NaN is not >= 0. The limit leaves room for what adds one to a position.
  return type(value) == 'number' and value >= 0 and math.floor(math.min(value, 2 ^ 30)) or 0
end

--- @param value any
--- @return string? text Without control characters but newline and tab.
local function to_text(value)
  if type(value) == 'string' then
    return (value:gsub('[%z\1-\8\11-\31\127]', ' '))
  end
end

--- @param value any
--- @return (string|integer)? code
local function to_code(value)
  local number = tonumber(value)
  -- |setqflist()| takes only an integer. NaN fails both checks.
  if number and not (number % 1 == 0 and math.abs(number) < 2 ^ 30) then
    return nil
  end
  return type(value) == 'number' and value --[[@as integer]] or to_text(value)
end

--- Builds a diagnostic from what the remote sent, which can be anything.
---
--- @param d table
--- @return vim.Diagnostic.Set
local function to_diagnostic(d)
  local tags = type(d._tags) == 'table' and d._tags or {}
  local lnum = to_position(d.lnum)
  return {
    lnum = lnum,
    col = to_position(d.col),
    -- |vim.diagnostic.set()| raises an error for some which end before they start.
    end_lnum = math.max(lnum, to_position(d.end_lnum)),
    end_col = to_position(d.end_col),
    severity = vim.diagnostic.severity[d.severity] and tonumber(d.severity),
    message = to_text(d.message) or '',
    source = to_text(d.source),
    code = to_code(d.code),
    -- Set by the LSP client: unused and deprecated code looks different.
    _tags = { unnecessary = tags.unnecessary == true, deprecated = tags.deprecated == true },
  }
end

--- Handles a MessagePack-RPC message of the remote, which is not trusted.
---
--- @param session nvim.remotesync.diagnostic.Session
--- @param id string Names the remote buffer.
--- @param msg any
local function receive(session, id, msg)
  local buf = session.buf
  if type(msg) ~= 'table' then
    return
  end
  local kind, second, third, result = unpack(msg, 1, 4)
  if kind == 1 and third ~= vim.NIL then -- For example, the remote is too old for this.
    fail(session, 'the remote refused')
  elseif kind == 1 and second == 1 and type(result) == 'table' and type(result.id) == 'number' then
    local params = { watch_code, { id, result.id } }
    session.pipe:write(vim.mpack.encode({ 0, 2, 'nvim_exec_lua', params }))
  elseif
    kind == 2
    and second == 'remotesync_diagnostics'
    and type(third) == 'table'
    and type(third[1]) == 'table'
    and api.nvim_buf_is_loaded(buf)
  then
    local diagnostics = {} --- @type vim.Diagnostic.Set[]
    for _, d in ipairs(third[1]) do
      if type(d) == 'table' then
        table.insert(diagnostics, to_diagnostic(d))
      end
    end
    vim.diagnostic.set(ns, buf, diagnostics)
  elseif
    kind == 2
    and second == 'remotesync_lsp'
    and type(third) == 'table'
    and api.nvim_buf_is_loaded(buf)
  then
    require('nvim.remotesync.lsp').receive(buf, session.chan, third)
  end
end

--- Shows the diagnostics of the remote buffer in `buf`, and offers its language servers, until the
--- channel `chan` closes. Does not wait, and does nothing if it was called for this channel before.
---
--- @param buf integer
--- @param addr string Of the remote: its socket, or `ssh://[user@]host[:port]`.
--- @param chan integer
--- @param id string Names the remote buffer, as in `_remote_edit()`.
function M.attach(buf, addr, chan, id)
  local old = sessions[buf]
  if old then
    if old.chan == chan then
      return
    end
    -- What it has shown stays until the new one replaces it.
    close(old)
  end
  --- @type nvim.remotesync.diagnostic.Session
  local session = { buf = buf, chan = chan, pipe = assert(vim.uv.new_pipe()) }
  sessions[buf] = session
  local unpacker = vim.mpack.Unpacker()

  local read = vim.schedule_wrap(function(_, chunk)
    local pos = 1
    -- A message can close the connection, by what an autocommand does.
    while not session.pipe:is_closing() do
      if not chunk then
        return stop(session)
      elseif pos > #chunk then
        return
      end
      local ok, msg
      ok, msg, pos = pcall(unpacker, chunk, pos)
      if not ok then
        return fail(session, 'the remote sent what is not MessagePack')
      elseif msg ~= nil then -- Nil if the rest comes later.
        receive(session, id, msg)
      end
    end
  end)

  -- A read or save has just connected, so there is a tunnel to take the socket of.
  if vim.startswith(addr, 'ssh://') then
    addr = assert(require('nvim.remotesync.ssh').sock_of(addr))
  end
  session.pipe:connect(
    addr,
    vim.schedule_wrap(function(err)
      if session.pipe:is_closing() then
        return
      elseif err then
        return fail(session, err)
      end
      session.pipe:read_start(read)
      -- The channel which this connection is on the remote, to send to.
      session.pipe:write(vim.mpack.encode({ 0, 1, 'nvim_get_chan_info', { 0 } }))
    end)
  )
end

local augroup = api.nvim_create_augroup('nvim.remotesync.diagnostic')

nvim_on('VimLeavePre', augroup, function()
  for _, session in pairs(sessions) do
    close(session)
  end
end)

nvim_on('ChanClose', augroup, function()
  for buf, session in pairs(sessions) do
    if session.chan == assert(vim.v.event.info).id then
      sessions[buf] = nil
      stop(session)
    end
  end
end)

-- The remote side. Runs in the remote Nvim, called through RPC.

--- Sends the diagnostics and language servers of a buffer to a channel, now and when they change,
--- until the channel closes.
---
--- @param id string Names the buffer, as in `_remote_edit()`.
--- @param chan integer
function M._remote_watch(id, chan)
  local remotesync = require('nvim.remotesync')
  local group = api.nvim_create_augroup('nvim.remotesync.diagnostic.' .. chan, {})

  local function send()
    local buf = remotesync._remote_buf(id)
    if not buf then -- vim.diagnostic.get(nil) is all buffers.
      return
    end
    -- Only what is shown: e.g. "user_data" can hold values which cannot be sent.
    local diagnostics = vim.tbl_map(function(d)
      return {
        lnum = d.lnum,
        col = d.col,
        end_lnum = d.end_lnum,
        end_col = d.end_col,
        severity = d.severity,
        message = d.message,
        source = d.source,
        code = d.code,
        _tags = d._tags,
      }
    end, vim.diagnostic.get(buf))
    -- Fails if the channel closed, and |ChanClose| is still to come.
    pcall(vim.rpcnotify, chan, 'remotesync_diagnostics', diagnostics)
  end

  nvim_on('DiagnosticChanged', group, function(ev)
    if ev.buf == remotesync._remote_buf(id) then
      send()
    end
  end)
  nvim_on('ChanClose', group, function()
    if assert(vim.v.event.info).id == chan then
      api.nvim_del_augroup_by_id(group)
    end
  end)
  send()
  require('nvim.remotesync.lsp')._remote_watch(id, chan)
end

return M
