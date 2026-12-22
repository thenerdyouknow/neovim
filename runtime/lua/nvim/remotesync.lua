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
local save_code = "return { pcall(require('nvim.remotesync')._remote_save, ...) }"

--- @class (private) nvim.remotesync.File
--- @field id integer Names the `Target` of the edits.
--- @field path string Absolute path on the remote.
--- @field text string Lines joined by "\n".
--- @field modified boolean

--- @param err string
--- @return string reason One line.
local function short_reason(err)
  -- Cut first: cmd_errmsg() is slow on long texts.
  return util.cmd_errmsg(err:sub(1, 1000))
end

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

--- Finds the arguments for |nvim_buf_set_lines()| which turn `old` into `new`.
---
--- @param old string[]
--- @param new string[]
--- @return integer first Zero-based.
--- @return integer last Not included.
--- @return string[] lines
local function diff(old, new)
  local first, last, new_last = 0, #old, #new
  while first < last and old[first + 1] == new[first + 1] do
    first = first + 1
  end
  while last > first and new_last > first and old[last] == new[new_last] do
    last, new_last = last - 1, new_last - 1
  end
  return first, last, vim.list_slice(new, first + 1, new_last)
end

--- A local buffer and its connection to the remote file.
---
--- @class (private) nvim.remotesync.Link
--- @field buf integer
--- @field name string Name of `buf` while it is the remote file.
--- @field chan integer
--- @field id integer Names the `Target` on the remote.
--- @field sent string[]? The lines which the remote has. Nil if unknown: edits are not sent then.

--- Only used on the local side. The index is the buffer.
local links = {} --- @type table<integer, nvim.remotesync.Link>

--- Sends what changed in the buffer since the last time, without waiting.
---
--- @param link nvim.remotesync.Link
local function send_changes(link)
  if not link.sent then
    return
  end
  local current = api.nvim_buf_get_lines(link.buf, 0, -1, true)
  local first, last, lines = diff(link.sent, current)
  -- Equal, for example after a preview was taken back.
  if first == last and #lines == 0 then
    return
  end
  -- The text of another file, or of a terminal, must stay here.
  local is_remote_file = api.nvim_buf_get_name(link.buf) == link.name
    and vim.bo[link.buf].buftype == 'acwrite'
  local edit = { link.id, first, last, lines }
  if is_remote_file and pcall(vim.rpcnotify, link.chan, 'nvim_exec_lua', edit_code, edit) then
    link.sent = current
  else
    link.sent = nil
    vim.fn.chanclose(link.chan)
    util.notify('remotesync', 'edits are no longer sent to the remote', vim.log.levels.WARN)
  end
end

--- Sends the edits of the buffer to the remote. Closes the connection when the buffer is unloaded,
--- or edited after it stopped being the remote file.
---
--- @param link nvim.remotesync.Link
local function attach(link)
  local is_scheduled = false
  links[link.buf] = link
  api.nvim_buf_attach(link.buf, false, {
    -- While a preview of 'inccommand' is shown, real edits are reported only with this. The preview
    -- itself is not sent, because Nvim takes it back before it runs scheduled functions. (Unless
    -- the preview function of a user command waits.)
    preview = true,
    -- Only says that something changed: the reported line numbers are not always right, e.g. for
    -- `gR`. Comparing all lines is slow, so do it once for all changes of a command.
    on_lines = function()
      if not is_scheduled then
        is_scheduled = true
        vim.schedule(function()
          is_scheduled = false
          send_changes(link)
        end)
      end
    end,
    on_detach = function()
      links[link.buf] = nil
      link.sent = nil
      vim.fn.chanclose(link.chan)
    end,
  })
end

--- @class (private) nvim.remotesync.Saved
--- @field size integer Of the file, in bytes.
--- @field text string? The new text, if autocommands on the remote changed it.

--- Asks the remote to save `lines`, and waits for the answer. It is not trusted, so it is checked
--- here. Raises an error if the file was not saved, or if that is unknown.
---
--- @param link nvim.remotesync.Link
--- @param lines string[]
--- @param force boolean
--- @return nvim.remotesync.Saved
local function request_save(link, lines, force)
  local opts, args = { timeout = M._timeout }, { link.id, lines, force }
  local ok, answer = pcall(vim.rpcrequest, link.chan, opts, 'nvim_exec_lua', save_code, args)
  if not ok then
    error('no answer, the file may or may not have been saved: ' .. answer, 0)
  end
  if type(answer) == 'table' then
    local is_saved, result = answer[1], answer[2]
    if is_saved == false and type(result) == 'string' then
      error(result, 0)
    elseif
      is_saved == true
      and type(result) == 'table'
      and type(result.size) == 'number'
      and (result.text == nil or type(result.text) == 'string')
    then
      return result
    end
  end
  error('malformed answer from the remote', 0)
end

--- Saves the whole text to the file on the remote. If autocommands there change the text, for
--- example a formatter, the buffer gets the result.
---
--- @param buf integer
--- @param name string Name to save to.
--- @param force boolean Overwrite changes made by others.
--- @return string size For the message to the user, as Nvim shows it: "12L, 340B".
local function save(buf, name, force)
  local link = links[buf]
  if not link or link.name ~= name then
    error('this buffer is not connected to the remote file', 0)
  elseif vim.tbl_isempty(api.nvim_get_chan_info(link.chan)) then
    error('the connection to the remote is lost', 0)
  end

  local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
  link.sent = nil -- Unknown, unless saving succeeds.
  local saved = request_save(link, lines, force)
  if saved.text then
    local first, last, changed = diff(lines, vim.split(saved.text, '\n'))
    vim._with({ buf = buf, bo = { modifiable = true } }, function()
      api.nvim_buf_set_lines(buf, first, last, true, changed)
    end)
  end
  link.sent = api.nvim_buf_get_lines(buf, 0, -1, true)
  vim.bo[buf].modified = false
  -- An empty file has no lines, but a buffer always has one.
  return ('%sL, %sB'):format(saved.size == 0 and 0 or #link.sent, saved.size)
end

--- Shows a message in one line, as Nvim does after writing a file: if it is too long, "<" replaces
--- its start.
---
--- @param msg string
local function show_written(msg)
  local excess = vim.fn.strwidth(msg) - vim.v.echospace
  if excess > 0 then
    msg = '<' .. vim.fn.strcharpart(msg, excess + 1)
  end
  -- "_truncate": do not wait for a key, also after the second message of `:wall`.
  api.nvim_echo({ { msg } }, false, { _truncate = true })
end

--- Handles |BufWriteCmd|.
---
--- @param ev vim.api.keyset.create_autocmd.callback_args
local function on_write(ev)
  local path = ev.match:gsub('^remotesync://[^/]*/', '')
  local ok, result = pcall(save, ev.buf, ev.match, vim.v.cmdbang == 1)
  if ok then
    show_written(('"%s" %s written'):format(path, result))
  else
    -- Without this, `:wq` quits if there were no local changes.
    vim.bo[ev.buf].modified = true
    util.echo_err(('cannot save %s: %s'):format(path, short_reason(result)))
  end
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
    -- Before autocommands can change the text. Restoring 'undolevels' already runs OptionSet.
    local sent = api.nvim_buf_get_lines(buf, 0, -1, true)
    attach({ buf = buf, name = name, chan = chan, id = file.id, sent = sent })
  end)
  vim.bo[buf].modified = file.modified
  local group = api.nvim_create_augroup('nvim.remotesync', { clear = true })
  util.nvim_on('BufWriteCmd', group, { pattern = 'remotesync://*' }, on_write)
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
--- or renamed. If something else changes that buffer, later edits are dropped there, without a
--- message.
---
--- |:write| saves the text to the file on the remote. It fails if something else changed the text
--- or the file there. |:write|! overwrites such changes.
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
    error(('cannot open %s on %s: %s'):format(path, addr, short_reason(result)), 0)
  end
  return result
end

--- The remote buffer which one local buffer edits.
---
--- @class (private) nvim.remotesync.Target
--- @field buf integer
--- @field name string Name of `buf` when it was opened. A renamed buffer is another file.
--- @field tick integer? 'changedtick' after the last edit or save. Nil once an edit was dropped.

--- Only used on the remote. The index is the id.
local targets = {} --- @type nvim.remotesync.Target[]

--- Only used on the remote. Hash of the file when a buffer was last read from it or saved to it.
--- File times are too coarse on some systems to notice every change.
local hashes = {} --- @type table<integer, string>

--- @param name string
--- @return string
local function hash_file(name)
  local ok, bytes = pcall(vim.fn.readblob, name) --- @type boolean, any
  return ok and vim.fn.sha256(bytes) or 'missing'
end

--- Gets the hash which a file with the text of `buf` has, if it is UTF-8 with "\n" after each line.
--- For another format the hash differs, and load() reads the file again, which does no harm.
---
--- @param buf integer
--- @return string
local function hash_text(buf)
  return vim.fn.sha256(table.concat(api.nvim_buf_get_lines(buf, 0, -1, true), '\n') .. '\n')
end

--- Loads a file into a buffer, unless a loaded one has the same text or unsaved changes.
---
--- @param name string
--- @return integer buf
local function load(name)
  local stat, _, stat_err = vim.uv.fs_stat(name)
  local is_missing = stat_err == 'ENOENT'
  local is_readable = stat and stat.type == 'file' and vim.uv.fs_access(name, 'R')
  -- Loading a URL can run commands, and loading a named pipe can block.
  if vim._core.path_is_url(name) or not (is_missing or is_readable) then
    error('not a readable file', 0)
  end

  local buf = vim.fn.bufadd(name)
  local hash = hash_file(name)
  if vim.bo[buf].modified then
    -- Keep the old hash with the unsaved text: saving must notice that the file changed.
    hashes[buf] = hashes[buf] or hash
    return buf
  end

  local is_loaded = api.nvim_buf_is_loaded(buf)
  if not is_loaded or hash_text(buf) ~= hash then
    -- Nobody may be there to answer a question about a swap file ("A"), or to confirm a long
    -- message.
    local context = { go = { shortmess = vim.go.shortmess .. 'A' }, silent = true }
    vim._with(context, function()
      if is_loaded then
        vim._with({ buf = buf }, vim.cmd.edit)
      else
        vim.fn.bufload(buf)
      end
    end)
  end
  hashes[buf] = hash
  return buf
end

--- Gets the text of a file, loading it if needed. Runs on the remote.
---
--- @param path string
--- @return nvim.remotesync.File
function M._remote_open(path)
  local buf = load(vim.fn.fnamemodify(path, ':p'))
  local name = api.nvim_buf_get_name(buf)
  table.insert(targets, { buf = buf, name = name, tick = api.nvim_buf_get_changedtick(buf) })
  return {
    id = #targets,
    path = name,
    text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, true), '\n'),
    modified = vim.bo[buf].modified,
  }
end

--- Checks that nothing but the edits of one local Nvim changed the remote buffer.
---
--- @param target nvim.remotesync.Target
--- @return boolean
local function is_unchanged(target)
  return api.nvim_buf_is_loaded(target.buf)
    and api.nvim_buf_get_name(target.buf) == target.name
    and api.nvim_buf_get_changedtick(target.buf) == target.tick
end

--- Applies one edit from a local Nvim. Later edits build on it, so if it cannot be applied, or
--- something else changed the text, this and all later ones are dropped. Runs on the remote.
---
--- @param id integer
--- @param first integer Range as in |nvim_buf_set_lines()|.
--- @param last integer
--- @param lines string[]
function M._remote_edit(id, first, last, lines)
  local target = assert(targets[id])
  if
    is_unchanged(target) and pcall(api.nvim_buf_set_lines, target.buf, first, last, true, lines)
  then
    -- Not the new 'changedtick', which also counts what an autocommand changed meanwhile.
    target.tick = assert(target.tick) + 1
  else
    target.tick = nil
  end
end

--- Saves `lines` to the file. They are the whole text, so it does not matter which edits arrived.
--- Raises an error if that fails, or if something else changed the text or the file and `force` is
--- false. Runs on the remote.
---
--- @param id integer
--- @param lines string[]
--- @param force boolean
--- @return nvim.remotesync.Saved
function M._remote_save(id, lines, force)
  local target = assert(targets[id])
  local is_same = is_unchanged(target) and hashes[target.buf] == hash_file(target.name)
  if force then
    target.buf, target.tick = load(target.name), nil -- It may have been closed.
  elseif not is_same then
    error('something else changed it on the remote (add ! to overwrite)', 0)
  elseif
    vim.bo[target.buf].readonly
    or (vim.uv.fs_stat(target.name) and not vim.uv.fs_access(target.name, 'W'))
  then
    error('the file is read-only (add ! to override)', 0)
  end

  local buf = target.buf
  local first, last, changed = diff(api.nvim_buf_get_lines(buf, 0, -1, true), lines)
  api.nvim_buf_set_lines(buf, first, last, true, changed)
  -- Without "!" it can ask a question, and nobody may be there to answer.
  local ok, err = pcall(vim._with, { buf = buf, silent = true }, function()
    vim.cmd.write({ bang = true })
  end)
  -- If overwriting the changes of others failed, they still need a "!".
  if ok or is_same then
    target.tick = api.nvim_buf_get_changedtick(buf)
    hashes[buf] = hash_file(target.name)
  end
  if not ok then
    error(err, 0)
  elseif vim.bo[buf].modified then
    error('the remote buffer still has unsaved changes', 0)
  end
  local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, true), '\n')
  return {
    size = vim.fn.getfsize(target.name),
    text = text ~= table.concat(lines, '\n') and text or nil,
  }
end

return M
