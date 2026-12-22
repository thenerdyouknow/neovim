--- Edits a file of another ("remote") Nvim in this ("local") one. The remote needs no setup: the
--- local side calls the `_remote_` functions of this module there, through RPC.
---
--- The remote is not trusted: it must not be able to run code here, nor to read or change anything
--- but the buffer of its file.

local api = vim.api
local util = require('vim._core.util')

local M = {}

--- Time limit for a request, in milliseconds. Tests shorten it.
M._timeout = 10000

local open_code = "return require('nvim.remotesync')._remote_open(...)"
local edit_code = "require('nvim.remotesync')._remote_edit(...)"

--- @class (private) nvim.remotesync.File
--- @field id integer
--- @field path string Absolute path on the remote.
--- @field text string Lines joined by "\n".
--- @field modified boolean

--- @class (private) nvim.remotesync.Session
--- @field chan integer
--- @field id integer

--- @class (private) nvim.remotesync.Target
--- @field buf integer
--- @field tick integer

local sessions = {} --- @type table<integer, nvim.remotesync.Session>
local targets = {} --- @type table<integer, nvim.remotesync.Target>
local next_id = 0

--- Gets a file from the remote. The answer is not trusted, so it is checked here.
---
--- @param chan integer
--- @param path string
--- @return nvim.remotesync.File
local function fetch(chan, path)
  local opts = { timeout = M._timeout }
  local ok, file = pcall(vim.rpcrequest, chan, opts, 'nvim_exec_lua', open_code, { path })
  if not ok then
    error(file, 0)
  end
  if
    type(file) ~= 'table'
    or type(file.id) ~= 'number'
    or type(file.path) ~= 'string'
    or type(file.text) ~= 'string'
    or type(file.modified) ~= 'boolean'
  then
    error('malformed answer from the remote', 0)
  end
  -- A remote-chosen path becomes a buffer name, which Nvim treats as a file path. Refuse
  -- characters which are unsafe there.
  if file.path:find('[%c`]') then
    error('not a valid path', 0)
  end
  return file
end

--- Shows a fetched file in a new buffer, in the current window.
---
--- @param addr string
--- @param file nvim.remotesync.File
--- @return integer buf
local function show(addr, file)
  -- The encoded address has no "/", so the first one ends it. The path follows as it is.
  local name = ('remotesync://%s/%s'):format(vim.uri.encode(addr, 'rfc2396'), file.path)
  if vim.fn.bufloaded(name) == 1 then
    error('it is already open', 0)
  end

  vim.cmd.enew()
  local buf = api.nvim_get_current_buf()
  -- Never overwrite a buffer which is not the new one.
  if api.nvim_buf_get_name(buf) ~= '' or vim.fn.wordcount().bytes > 0 or vim.bo[buf].modified then
    error('an autocommand switched to another buffer', 0)
  end
  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].swapfile = false
  vim.bo[buf].modeline = false -- The remote must not set options.
  -- Undo must not remove the opened text, and 'modifiable' may be off by default.
  vim._with({ buf = buf, bo = { undolevels = -1, modifiable = true } }, function()
    api.nvim_buf_set_lines(buf, 0, -1, true, vim.split(file.text, '\n'))
  end)
  vim.bo[buf].modified = file.modified
  -- Named only once it is filled: if an autocommand fails here, the text is already there.
  api.nvim_buf_set_name(buf, name)
  if vim.fn.exists('#filetypedetect#BufRead') == 1 then
    api.nvim_exec_autocmds('BufRead', { group = 'filetypedetect', buf = buf })
  end
  return buf
end

--- Sends local edits of `buf` to the remote without waiting, and closes `chan` when unloaded.
---
--- @param buf integer
--- @param chan integer
--- @param id integer
local function attach(buf, chan, id)
  local attached = api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, first, last, new_last)
      local session = sessions[buf]
      if not session then
        return true
      end
      local lines = api.nvim_buf_get_lines(buf, first, new_last, true)
      local ok = pcall(
        vim.rpcnotify,
        session.chan,
        'nvim_exec_lua',
        edit_code,
        { session.id, first, last, lines }
      )
      if not ok then
        sessions[buf] = nil
        util.notify('remotesync', 'lost connection to the remote', vim.log.levels.WARN)
        return true
      end
    end,
    on_detach = function()
      local session = sessions[buf]
      if session then
        sessions[buf] = nil
        vim.fn.chanclose(session.chan)
      end
    end,
  })
  if not attached then
    error('buffer was unloaded', 0)
  end
  sessions[buf] = { chan = chan, id = id }
end

--- Opens a file of a remote Nvim in the current window. Like |:edit|, it blocks until the file is
--- there. Raises an error if that fails, or if the file is already open.
---
--- @param addr string Absolute socket path of the remote server.
--- @param path string File on the remote: absolute, `~`, or relative to the remote's cwd.
--- @return integer buf
function M.open(addr, path)
  local chan --- @type integer?
  local ok, result = pcall(function()
    -- "trust": reject API calls from the remote, which could run any code.
    chan = vim.fn.sockconnect('pipe', addr, { rpc = true, trust = false })
    local file = fetch(chan, path)
    local buf = show(addr, file)
    attach(buf, chan, file.id)
    return buf
  end)
  if not ok then
    if chan then
      vim.fn.chanclose(chan)
    end
    -- Cut first: cmd_errmsg() is slow on long texts.
    local reason = util.cmd_errmsg(result:sub(1, 1000))
    error(('cannot open %s on %s: %s'):format(path, addr, reason), 0)
  end
  return result
end

--- Gets the text of a file, loading it if needed. Runs on the remote.
---
--- @param path string
--- @return nvim.remotesync.File
function M._remote_open(path)
  local name = vim.fn.fnamemodify(path, ':p')
  local stat, _, stat_err = vim.uv.fs_stat(name)
  local is_missing = stat_err == 'ENOENT'
  local is_readable = stat and stat.type == 'file' and vim.uv.fs_access(name, 'R')
  -- Loading a URL can run commands, and loading a named pipe can block.
  if vim._core.path_is_url(name) or not (is_missing or is_readable) then
    error('not a readable file', 0)
  end

  local buf = vim.fn.bufadd(name)
  -- "A": do not ask what to do about a swap file, nobody may be there to answer.
  local context = { go = { shortmess = vim.go.shortmess .. 'A' } }
  local ok, err = pcall(vim._with, context, function()
    vim.fn.bufload(buf)
  end)
  if not ok then
    -- An autocommand failed, and the buffer may be empty. The next request must not get that.
    api.nvim_buf_delete(buf, { force = true, unload = true })
    error(err, 0)
  end
  next_id = next_id + 1
  targets[next_id] = { buf = buf, tick = api.nvim_buf_get_changedtick(buf) }
  return {
    id = next_id,
    path = api.nvim_buf_get_name(buf),
    text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, true), '\n'),
    modified = vim.bo[buf].modified,
  }
end

--- Applies one edit from a local Nvim. Runs on the remote.
---
--- @param id integer
--- @param first integer
--- @param last integer
--- @param lines string[]
function M._remote_edit(id, first, last, lines)
  local target = targets[id]
  if
    not target
    or not api.nvim_buf_is_loaded(target.buf)
    or api.nvim_buf_get_changedtick(target.buf) ~= target.tick
  then
    targets[id] = nil
    return
  end
  local ok = pcall(api.nvim_buf_set_lines, target.buf, first, last, true, lines)
  if not ok then
    targets[id] = nil
    return
  end
  target.tick = api.nvim_buf_get_changedtick(target.buf)
end

return M
