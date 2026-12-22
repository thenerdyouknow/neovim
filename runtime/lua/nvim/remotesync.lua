--- Edits a file of another ("remote") Nvim in this ("local") one. The module runs on both sides:
--- the local side calls the `_remote_` functions through RPC. The remote is not trusted.

local api = vim.api
local util = require('vim._core.util')

local M = {}

--- @class (private) nvim.remotesync.Conn
--- @field pipe uv.uv_pipe_t
--- @field last_id integer Id of the last request.
--- @field pending table<integer, fun(err: string?, result: any)> Requests without a response.

--- @class (private) nvim.remotesync.File
--- @field path string Absolute path on the remote.
--- @field lines string[]
--- @field filetype string
--- @field modified boolean

--- Closes the connection. Requests without a response fail with `err`.
---
--- @param conn nvim.remotesync.Conn
--- @param err string
local function close(conn, err)
  if conn.pipe:is_closing() then
    return
  end
  conn.pipe:close()
  local pending = conn.pending
  conn.pending = {}
  for _, on_response in pairs(pending) do
    on_response(err)
  end
end

--- Handles a message of the remote. Only a response to one of our requests has any effect.
---
--- @param conn nvim.remotesync.Conn
--- @param msg any
local function receive(conn, msg)
  if type(msg) ~= 'table' then
    return close(conn, 'malformed message from the remote')
  end
  local on_response = msg[1] == 1 and conn.pending[msg[2]]
  if not on_response then
    return
  end

  local rpc_err, response = msg[3], msg[4]
  local err, result --- @type any, any
  if rpc_err ~= vim.NIL then
    err = type(rpc_err) == 'table' and rpc_err[2] or false
  elseif type(response) == 'table' then
    err, result = response.err, response.result
  else
    err = false
  end
  if err ~= nil and type(err) ~= 'string' then
    return close(conn, 'malformed response from the remote')
  end
  conn.pending[msg[2]] = nil
  on_response(err and util.cmd_errmsg(err), result)
end

--- Reads messages of the remote and handles them on the main loop, in order.
---
--- @param conn nvim.remotesync.Conn
local function start_reading(conn)
  local unpacker = vim.mpack.Unpacker() --- @type fun(data: string, pos: integer): any, integer
  local on_read --- @type fun(read_err: string?, data: string?)

  --- @param msgs any[]
  --- @param err string? Reason to close the connection after handling `msgs`.
  local handle = vim.schedule_wrap(function(msgs, err)
    for _, msg in ipairs(msgs) do
      receive(conn, msg)
    end
    if err then
      close(conn, err)
    elseif not conn.pipe:is_closing() then
      conn.pipe:read_start(on_read)
    end
  end)

  function on_read(read_err, data)
    -- Read on only after handling this: a flood must not fill the memory or block the editor.
    conn.pipe:read_stop()
    if not data then
      return handle({}, read_err or 'connection closed')
    end
    local msgs, pos = {}, 1
    while pos <= #data do
      local ok, msg, next_pos = pcall(unpacker, data, pos)
      if not ok then
        return handle(msgs, 'invalid data from the remote: ' .. msg)
      end
      table.insert(msgs, msg) -- Nothing if the message is not complete yet.
      pos = next_pos
    end
    handle(msgs)
  end

  conn.pipe:read_start(on_read)
end

--- Connects to the remote and starts reading from it.
---
--- @param addr string Socket path of the remote.
--- @param callback fun(err: string?, conn: nvim.remotesync.Conn?) Called on the main loop.
local function connect(addr, callback)
  local pipe = assert(vim.uv.new_pipe())
  pipe:connect(
    addr,
    vim.schedule_wrap(function(err)
      if err then
        pipe:close()
        return callback(('cannot connect to %s: %s'):format(addr, err))
      end
      local conn = { pipe = pipe, last_id = 0, pending = {} } --- @type nvim.remotesync.Conn
      start_reading(conn)
      callback(nil, conn)
    end)
  )
end

--- Calls a function of this module on the remote. Does not block.
---
--- @param conn nvim.remotesync.Conn
--- @param name string Name of the function. It returns a result, or `nil, errmsg`.
--- @param args any[]
--- @param on_response fun(err: string?, result: any) Called on the main loop. Must check `result`.
local function request(conn, name, args, on_response)
  local code = [[
    local name, args = ...
    local result, err = require('nvim.remotesync')[name](unpack(args))
    return { result = result, err = err }
  ]]
  conn.last_id = conn.last_id + 1
  conn.pending[conn.last_id] = on_response
  -- If the connection is lost, reading reports it.
  conn.pipe:write(vim.mpack.encode({ 0, conn.last_id, 'nvim_exec_lua', { code, { name, args } } }))
end

--- @param value any
--- @return boolean
local function is_file(value)
  return type(value) == 'table'
    and type(value.path) == 'string'
    and not value.path:find('%z')
    and type(value.filetype) == 'string'
    and type(value.modified) == 'boolean'
    and vim.islist(value.lines)
    and #value.lines > 0
    and vim.iter(value.lines):all(function(line)
      return type(line) == 'string' and not line:find('\n')
    end)
end

--- Creates the local buffer of a remote file and shows it.
---
--- @param win integer
--- @param file nvim.remotesync.File
--- @return integer? buf
--- @return string? err
local function show_file(win, file)
  local buf = api.nvim_create_buf(true, false)
  vim.bo[buf].swapfile = false
  vim.bo[buf].buftype = 'acwrite'
  -- Undo must not remove the opened text.
  local undolevels = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1
  api.nvim_buf_set_lines(buf, 0, -1, true, file.lines)
  vim.bo[buf].undolevels = undolevels
  vim.bo[buf].modified = file.modified

  -- Fails if the file is open already, if the window is gone or may not show another buffer, or if
  -- the remote sent an invalid 'filetype'.
  local ok, err = pcall(function()
    api.nvim_buf_set_name(buf, 'remotesync://' .. file.path)
    api.nvim_win_set_buf(win, buf)
    -- After showing the buffer: FileType autocommands may set window options.
    vim.bo[buf].filetype = file.filetype
  end)
  if ok then
    return buf
  end
  -- An autocommand may have deleted it.
  if api.nvim_buf_is_valid(buf) then
    api.nvim_buf_delete(buf, { force = true })
  end
  return nil, util.cmd_errmsg(err)
end

--- Opens a file of a remote Nvim in the current window. Does not block, and waits for the remote as
--- long as the connection lasts.
---
--- @param addr string Socket path of the remote server.
--- @param path string File on the remote: absolute, `~`, or relative to the remote's cwd.
--- @param callback? fun(err: string?, buf: integer?) Called once, on the main loop. Without it an
--- error is shown with |vim.notify()|.
function M.open(addr, path, callback)
  vim.validate('addr', addr, 'string')
  vim.validate('path', path, 'string')
  vim.validate('callback', callback, 'function', true)

  callback = callback
    or function(err)
      if err then
        util.notify('remotesync', err)
      end
    end
  local win = api.nvim_get_current_win()

  connect(addr, function(connect_err, conn)
    if not conn then
      return callback(connect_err)
    end
    request(conn, '_remote_open', { path }, function(err, file)
      close(conn, 'connection closed')
      if err then
        return callback(err)
      elseif not is_file(file) then
        return callback('malformed file from the remote')
      end
      local buf, show_err = show_file(win, file)
      callback(show_err, buf)
    end)
  end)
end

--- Gets the text and state of a file, loading it if needed. Runs on the remote.
---
--- @param path string
--- @return nvim.remotesync.File? file
--- @return string? err
function M._remote_open(path)
  local name = vim.fn.fnamemodify(path, ':p')
  if name:find('^%a[%w+.-]*://') then
    -- Loading a URL can run commands, see `BufReadCmd`.
    return nil, name .. ' is not a file'
  end
  -- bufload() gives an empty buffer for an unreadable file, and may block on a special one.
  local stat, stat_err, stat_code = vim.uv.fs_stat(name)
  if not stat and stat_code ~= 'ENOENT' then
    return nil, stat_err
  elseif stat and stat.type ~= 'file' then
    return nil, name .. ' is not a file'
  elseif stat and not vim.uv.fs_access(name, 'R') then
    return nil, name .. ' is not readable'
  end

  local buf = vim.fn.bufadd(name)
  -- "A": no message about an existing swap file. It would wait for a key if the remote has a UI.
  local context = { go = { shortmess = vim.go.shortmess .. 'A' } }
  local ok, err = pcall(vim._with, context, function()
    vim.fn.bufload(buf)
  end)
  if not ok then
    -- An autocommand failed, so the text may not be what it should be. Do not keep it for later.
    api.nvim_buf_delete(buf, { force = true, unload = true })
    return nil, err
  end
  return {
    path = api.nvim_buf_get_name(buf),
    lines = api.nvim_buf_get_lines(buf, 0, -1, true),
    filetype = vim.bo[buf].filetype,
    modified = vim.bo[buf].modified,
  }
end

return M
