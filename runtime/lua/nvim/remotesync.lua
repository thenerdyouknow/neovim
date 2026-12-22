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
--- @field id integer Names the `Target` of the edits.
--- @field path string Absolute path on the remote.
--- @field text string Lines joined by "\n".
--- @field modified boolean

--- Gets a file from the remote. The answer is not trusted, so it is checked here.
---
--- @param chan integer
--- @param path string
--- @return nvim.remotesync.File
local function fetch(chan, path)
  local opts = { timeout = M._timeout }
  local file = vim.rpcrequest(chan, opts, 'nvim_exec_lua', open_code, { path })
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

--- Sends every edit of `buf` to the remote, without waiting. Closes `chan` when `buf` is unloaded,
--- or edited after it was renamed.
---
--- @param buf integer
--- @param name string Name of `buf` as long as it is the remote file.
--- @param chan integer
--- @param id integer
local function attach(buf, name, chan, id)
  local remote_count = api.nvim_buf_line_count(buf)
  api.nvim_buf_attach(buf, false, {
    on_lines = function(_, _, _, first, last, new_last)
      -- Nvim reports some changes of an empty buffer wrongly: |:append| removes the empty line
      -- without telling. Then the line counts do not add up, and the whole text is sent.
      local count = api.nvim_buf_line_count(buf)
      if remote_count - last + new_last ~= count then
        first, last, new_last = 0, -1, -1
      end
      remote_count = count

      local edit = { id, first, last, api.nvim_buf_get_lines(buf, first, new_last, true) }
      -- A renamed buffer is another file, and its text must stay here.
      local is_renamed = api.nvim_buf_get_name(buf) ~= name
      if is_renamed or not pcall(vim.rpcnotify, chan, 'nvim_exec_lua', edit_code, edit) then
        vim.fn.chanclose(chan)
        util.notify('remotesync', 'edits are no longer sent to the remote', vim.log.levels.WARN)
        return true -- Detach, so that this is said only once.
      end
    end,
    on_detach = function()
      vim.fn.chanclose(chan)
    end,
  })
end

--- Shows a fetched file in a new buffer, in the current window, and starts to send its edits.
---
--- @param addr string
--- @param chan integer
--- @param file nvim.remotesync.File
--- @return integer buf
local function show(addr, chan, file)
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
    attach(buf, name, chan, file.id) -- Before autocommands can change the text.
  end)
  vim.bo[buf].modified = file.modified
  -- Named only once it is filled: if an autocommand fails here, the text is already there.
  api.nvim_buf_set_name(buf, name)
  if vim.fn.exists('#filetypedetect#BufRead') == 1 then
    api.nvim_exec_autocmds('BufRead', { group = 'filetypedetect', buf = buf })
  end
  return buf
end

--- Opens a file of a remote Nvim in the current window. Like |:edit|, it blocks until the file is
--- there. Raises an error if that fails, or if the file is already open.
---
--- Edits are sent to the buffer on the remote as they are made, until the local buffer is unloaded
--- or renamed. They are not saved to the file.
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
    return show(addr, chan, file)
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

--- The remote buffer which one local buffer edits.
---
--- @class (private) nvim.remotesync.Target
--- @field buf integer
--- @field tick integer 'changedtick' after the last edit.

--- Only used on the remote.
local targets = {} --- @type table<integer, nvim.remotesync.Target>
local last_id = 0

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
  last_id = last_id + 1
  targets[last_id] = { buf = buf, tick = api.nvim_buf_get_changedtick(buf) }
  return {
    id = last_id,
    path = api.nvim_buf_get_name(buf),
    text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, true), '\n'),
    modified = vim.bo[buf].modified,
  }
end

--- Applies one edit from a local Nvim. Later edits build on it, so if it cannot be applied, or
--- something else changed the text, this and all later ones are dropped. Runs on the remote.
---
--- @param id integer
--- @param first integer
--- @param last integer
--- @param lines string[]
function M._remote_edit(id, first, last, lines)
  local target = targets[id]
  local is_unchanged = target
    and api.nvim_buf_is_loaded(target.buf)
    and api.nvim_buf_get_changedtick(target.buf) == target.tick
  if is_unchanged and pcall(api.nvim_buf_set_lines, target.buf, first, last, true, lines) then
    target.tick = api.nvim_buf_get_changedtick(target.buf)
  else
    targets[id] = nil
  end
end

return M
