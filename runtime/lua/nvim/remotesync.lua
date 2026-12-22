--- Edits a file of another ("remote") Nvim in this ("local") one. The module runs on both sides:
--- the local side calls the `_remote_` functions through RPC.

local api = vim.api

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

--- Closes the connection. Requests which have no response yet fail with `err`.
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

--- Handles a message of the remote. Only responses to own requests are accepted: nothing else which
--- the remote sends has any effect.
---
--- @param conn nvim.remotesync.Conn
--- @param msg any
local function receive(conn, msg)
  if type(msg) ~= 'table' or msg[1] ~= 1 then
    return
  end
  local id, err, response = msg[2], msg[3], msg[4]
  local on_response = conn.pending[id]
  if not on_response then
    return
  end
  conn.pending[id] = nil
  if err ~= vim.NIL then
    on_response(err[2])
  else
    on_response(response.err, response.result)
  end
end

--- Reads messages of the remote and handles them on the main loop, in order.
---
--- @param conn nvim.remotesync.Conn
local function start_reading(conn)
  local unpacker = vim.mpack.Unpacker() --- @type fun(data: string, pos: integer): any, integer

  --- @param err string
  local function schedule_close(err)
    vim.schedule(function()
      close(conn, err)
    end)
  end

  conn.pipe:read_start(function(read_err, data)
    if not data then
      return schedule_close(read_err or 'connection closed')
    end
    local pos = 1
    while pos <= #data do
      local ok, msg, next_pos = pcall(unpacker, data, pos)
      if not ok then
        conn.pipe:read_stop()
        return schedule_close('invalid data from the remote: ' .. msg)
      end
      pos = next_pos
      if msg ~= nil then
        vim.schedule(function()
          receive(conn, msg)
        end)
      end
    end
  end)
end

--- @param addr string Socket path of the remote.
--- @param callback fun(err: string?, conn: nvim.remotesync.Conn?) Called on the main loop.
local function connect(addr, callback)
  local pipe = assert(vim.uv.new_pipe())
  pipe:connect(addr, function(err)
    vim.schedule(function()
      if err then
        pipe:close()
        return callback(('cannot connect to %s: %s'):format(addr, err))
      end
      local conn = { pipe = pipe, last_id = 0, pending = {} } --- @type nvim.remotesync.Conn
      start_reading(conn)
      callback(nil, conn)
    end)
  end)
end

--- Calls a function of this module on the remote. Does not block.
---
--- @param conn nvim.remotesync.Conn
--- @param name string Name of the function. It returns a result, or `nil, errmsg`.
--- @param args any[]
--- @param on_response fun(err: string?, result: any) Called on the main loop.
local function request(conn, name, args, on_response)
  local code = [[
    local name, args = ...
    local result, err = require('nvim.remotesync')[name](unpack(args))
    return { result = result, err = err }
  ]]
  conn.last_id = conn.last_id + 1
  conn.pending[conn.last_id] = on_response
  local msg = { 0, conn.last_id, 'nvim_exec_lua', { code, { name, args } } }
  conn.pipe:write(vim.mpack.encode(msg), function(err)
    if err then
      vim.schedule(function()
        close(conn, err)
      end)
    end
  end)
end

--- @param msg string
--- @param level integer
local function notify(msg, level)
  vim.notify('remotesync: ' .. msg, level)
end

--- Creates the local buffer of a remote file and shows it in the current window.
---
--- @param file nvim.remotesync.File
--- @return integer? buf
--- @return string? err
local function show_file(file)
  local name = 'remotesync://' .. file.path
  if vim.fn.bufexists(name) == 1 then
    return nil, ('buffer %s already exists'):format(name)
  end

  local buf = api.nvim_create_buf(true, false)
  -- Can fail: the current window may not allow another buffer.
  local shown, show_err = pcall(function()
    vim.bo[buf].swapfile = false
    vim.bo[buf].buftype = 'acwrite'
    api.nvim_buf_set_name(buf, name)
    -- Undo must not remove the opened text.
    local undolevels = vim.bo[buf].undolevels
    vim.bo[buf].undolevels = -1
    api.nvim_buf_set_lines(buf, 0, -1, true, file.lines)
    vim.bo[buf].undolevels = undolevels
    vim.bo[buf].modified = file.modified
    api.nvim_set_current_buf(buf)
  end)
  if not shown then
    api.nvim_buf_delete(buf, { force = true })
    return nil, tostring(show_err)
  end

  -- Set last: what FileType autocommands set for the window must apply to the one showing `buf`.
  vim.bo[buf].filetype = file.filetype
  return buf
end

--- Opens a file of a remote Nvim in the current window. Does not block.
---
--- @param addr string Socket path of the remote server.
--- @param path string File on the remote: absolute, `~`, or relative to the remote's cwd.
--- @param callback? fun(err: string?, buf: integer?) Called once, on the main loop. Without it an
--- error is shown with |vim.notify()|.
function M.open(addr, path, callback)
  vim.validate('addr', addr, 'string')
  vim.validate('path', path, 'string')
  vim.validate('callback', callback, 'function', true)

  --- @param err string?
  --- @param buf integer?
  local function done(err, buf)
    if callback then
      callback(err, buf)
    elseif err then
      notify(err, vim.log.levels.ERROR)
    end
  end

  connect(addr, function(connect_err, conn)
    if not conn then
      return done(connect_err)
    end
    request(conn, '_remote_open', { path }, function(err, file)
      local buf --- @type integer?
      if not err then
        buf, err = show_file(file)
      end
      if err then
        close(conn, err)
      end
      done(err, buf)
    end)
  end)
end

--- Loads the buffer of a file without ever asking a question, which would hang the remote.
---
--- @param name string Absolute path.
--- @return integer? buf
--- @return string? err
local function load_buf(name)
  local buf = vim.fn.bufadd(name)
  local swap_autocmd = api.nvim_create_autocmd('SwapExists', {
    callback = function()
      vim.v.swapchoice = 'e'
    end,
  })
  local ok, err = pcall(vim.fn.bufload, buf)
  api.nvim_del_autocmd(swap_autocmd)
  -- E325 is raised even though the question is answered. The text is loaded then.
  if not ok and not tostring(err):find('E325:') then
    -- Do not leave a partly loaded buffer: the next open would take its text for the file's.
    api.nvim_buf_delete(buf, { force = true, unload = true })
    return nil, tostring(err)
  end
  return buf
end

--- Gets the text and state of a file, loading it if needed. Runs on the remote.
---
--- @param path string
--- @return nvim.remotesync.File? file
--- @return string? err
function M._remote_open(path)
  local name = vim.fn.fnamemodify(path, ':p')
  -- bufload() gives an empty buffer for an unreadable file, and may block on a special one.
  local stat = vim.uv.fs_stat(name)
  if stat and stat.type ~= 'file' then
    return nil, name .. ' is not a file'
  elseif stat and not vim.uv.fs_access(name, 'R') then
    return nil, name .. ' is not readable'
  end

  local buf, err = load_buf(name)
  if not buf then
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
