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

--- Time limit for asking what changed. Short, as the user comes back and waits. Tests change it.
M._check_timeout = 1000

local open_code = "return require('nvim.remotesync')._remote_open(...)"
local edit_code = "require('nvim.remotesync')._remote_edit(...)"
local check_code = "return require('nvim.remotesync')._remote_check(...)"
-- "pcall": an error which the remote reports has a reason. After any other one it is unknown
-- whether the file was written.
local save_code = [[
  local ok, result = pcall(require('nvim.remotesync')._remote_save, ...)
  return ok and result or { err = result }
]]

--- @class (private) nvim.remotesync.File
--- @field id string Names the `Target` of the edits.
--- @field path string Absolute path on the remote.
--- @field text string Lines joined by "\n".
--- @field modified boolean

--- @class (private) nvim.remotesync.Fetched : nvim.remotesync.File
--- @field chan integer The local channel which it came over.
--- @field buf integer? The local buffer which it was read into.

--- Replaces control characters with spaces: one such as CR could make a message look like another
--- one.
---
--- @param text string
--- @return string line
local function one_line(text)
  -- In PUC Lua "%c" would also match parts of other characters.
  return (text:gsub('[%z\1-\31\127]', ' '))
end

--- Shortens an error to the reason which the user is shown.
---
--- @param err string
--- @return string reason One line.
local function short_reason(err)
  -- Cut first: cmd_errmsg() is slow on long texts.
  return one_line(util.cmd_errmsg(err:sub(1, 1000)))
end

--- Gets a file from the remote. The answer is not trusted, so it is checked here.
---
--- @param chan integer
--- @param path string
--- @param old_id string? As for `_remote_open()`.
--- @return nvim.remotesync.Fetched
local function request_file(chan, path, old_id)
  local opts, args = { timeout = M._timeout }, { path, chan, old_id }
  local file = vim.rpcrequest(chan, opts, 'nvim_exec_lua', open_code, args)
  if
    type(file) ~= 'table'
    or type(file.id) ~= 'string'
    or type(file.path) ~= 'string'
    or type(file.text) ~= 'string'
    or type(file.modified) ~= 'boolean'
  then
    error('malformed answer from the remote', 0)
  end
  -- A remote-chosen path becomes a buffer name, which Nvim treats as a file path. Refuse
  -- characters which are unsafe there.
  if file.path:find('`') or one_line(file.path) ~= file.path then
    error('not a valid path', 0)
  end
  -- Only the checked fields: the others of `Fetched` are ours.
  return { id = file.id, path = file.path, text = file.text, modified = file.modified, chan = chan }
end

--- @param addr string
--- @return integer chan
local function connect(addr)
  -- "trust": reject API calls from the remote, which could run any code.
  return vim.fn.sockconnect('pipe', addr, { rpc = true, trust = false })
end

--- Connects to a remote and gets a file from it.
---
--- @param addr string
--- @param path string
--- @param old_id string? As for `_remote_open()`.
--- @return nvim.remotesync.Fetched
local function fetch(addr, path, old_id)
  local chan = connect(addr)
  local ok, file = pcall(request_file, chan, path, old_id)
  if not ok then
    vim.fn.chanclose(chan)
    error(file, 0)
  end
  return file
end

--- Takes a buffer name apart.
---
--- @param name string "remotesync://<encoded address>/<absolute path>"
--- @return string addr
--- @return string path
local function parse_name(name)
  local addr, path = name:match('^remotesync://([^/]+)/(.+)$')
  -- A relative path could mean another file after a restart of the remote.
  if not (addr and path and (path:find('^[/\\]') or path:find('^[A-Za-z]:[/\\]'))) then
    error('expected remotesync://<address>/<absolute path>', 0)
  end
  return vim.uri.decode(addr), path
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
--- @field chan integer Closed on unload, and if an edit cannot be sent. |:write| replaces a closed
--- one.
--- @field id string Names the `Target` on the remote.
--- @field sent string[]? The lines which the remote has. Nil if unknown: edits are not sent then.
--- @field unloaded_lines string[]? The text which `buf` had when unloaded. Nil while attached.
--- @field warned string? The mark of the change which the user was last warned about.

--- The index is the buffer. An entry stays while the buffer is unloaded, for reading it again.
local links = {} --- @type table<integer, nvim.remotesync.Link>

--- Checks that the buffer of a link was not renamed, and is not a terminal now.
---
--- @param link nvim.remotesync.Link
--- @return boolean
local function is_remote_file(link)
  return api.nvim_buf_get_name(link.buf) == link.name and vim.bo[link.buf].buftype == 'acwrite'
end

--- Closes the connection of a link, and warns. |:write| connects again.
---
--- @param link nvim.remotesync.Link
--- @param warning string
local function disconnect(link, warning)
  link.sent = nil
  vim.fn.chanclose(link.chan)
  util.notify('remotesync', warning, vim.log.levels.WARN)
end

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
  local edit = { link.id, link.chan, first, last, lines }
  -- The text of another file, or of a terminal, must stay here.
  if is_remote_file(link) and pcall(vim.rpcnotify, link.chan, 'nvim_exec_lua', edit_code, edit) then
    link.sent = current
  else
    disconnect(link, 'edits are no longer sent to the remote')
  end
end

--- Sends the edits of the buffer to the remote. Closes the connection when the buffer is unloaded,
--- or edited after it stopped being the remote file. Keeps the link in `links`, also after unload.
---
--- @param link nvim.remotesync.Link
local function attach(link)
  local is_scheduled = false
  links[link.buf] = link
  link.unloaded_lines = nil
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
    -- Undo runs this last, and can have cleared 'modified'. That is wrong after a failed save: the
    -- file may no longer have the text which was opened or saved before.
    on_changedtick = function()
      if not link.sent then
        vim.bo[link.buf].modified = true
      end
    end,
    on_detach = function()
      link.unloaded_lines = api.nvim_buf_get_lines(link.buf, 0, -1, true)
      link.sent = nil
      vim.fn.chanclose(link.chan)
    end,
  })
end

--- Changes only the lines which differ, so that cursors and marks elsewhere stay.
---
--- @param buf integer
--- @param text string Lines joined by "\n".
local function replace_text(buf, text)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
  local first, last, changed = diff(lines, vim.split(text, '\n'))
  if first == last and #changed == 0 then
    return -- Setting nothing would still give a step for undo.
  end
  -- 'modifiable' may be off.
  vim._with({ buf = buf, bo = { modifiable = true } }, function()
    api.nvim_buf_set_lines(buf, first, last, true, changed)
  end)
end

--- @class (private) nvim.remotesync.Saved
--- @field size integer Of the file, in bytes.
--- @field text string? The new text, if autocommands on the remote changed it.

--- Asks the remote to save `lines`, and waits for the answer. It is not trusted, so it is checked
--- here. Raises an error if saving failed, also if only an autocommand after writing failed, or if
--- there was no answer.
---
--- @param link nvim.remotesync.Link
--- @param path string
--- @param lines string[]
--- @param force boolean
--- @return nvim.remotesync.Saved
local function request_save(link, path, lines, force)
  local opts, args = { timeout = M._timeout }, { link.id, link.chan, path, lines, force }
  local ok, answer = pcall(vim.rpcrequest, link.chan, opts, 'nvim_exec_lua', save_code, args)
  if not ok then
    error('no answer, the file may or may not have been saved: ' .. short_reason(answer), 0)
  end
  if type(answer) == 'table' and type(answer.err) == 'string' then
    error(answer.err, 0)
  elseif
    type(answer) ~= 'table'
    or type(answer.size) ~= 'number'
    or (answer.text ~= nil and type(answer.text) ~= 'string')
  then
    error('malformed answer from the remote', 0)
  end
  return answer
end

--- Saves the whole text to the file on the remote. If autocommands there change the text, for
--- example a formatter, the buffer gets the result.
---
--- @param buf integer
--- @param name string Name to save to.
--- @param force boolean Overwrite changes made by others.
--- @return integer size Of the file, in bytes.
local function save(buf, name, force)
  -- Turned off only after success. So `:wq` does not quit after a failure, and undoing what a
  -- formatter on the remote changed gives unsaved text, also if there were no local changes.
  vim.bo[buf].modified = true
  local link = links[buf]
  -- An unloaded or emptied buffer does not have the text of the file.
  if not link or link.unloaded_lines or link.name ~= name then
    error('this buffer is not connected to the remote file', 0)
  end
  link.sent = nil -- Unknown, unless saving succeeds.
  local addr, path = parse_name(name)
  if vim.tbl_isempty(api.nvim_get_chan_info(link.chan)) then
    link.chan = connect(addr)
  end

  local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
  local saved = request_save(link, path, lines, force)
  if saved.text then
    replace_text(buf, saved.text)
  end
  link.sent = api.nvim_buf_get_lines(buf, 0, -1, true)
  vim.bo[buf].modified = false
  return saved.size
end

--- Shows a message in one line, as Nvim does after writing a file: if it is too long, "<" replaces
--- its start.
---
--- @param buf integer
--- @param path string
--- @param size integer
local function show_written(buf, path, size)
  -- An empty file has no lines, but a buffer always has one.
  local count = size == 0 and 0 or api.nvim_buf_line_count(buf)
  local written = vim.go.shortmess:find('W') and '' or ' written'
  local msg = ('"%s" %sL, %sB%s'):format(path, count, size, written)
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
    show_written(ev.buf, path, result)
  else
    util.echo_err(('cannot save %s: %s'):format(path, short_reason(result)))
  end
end

--- Replaces the text of a buffer which is being read. Undo cannot remove it.
---
--- @param buf integer
--- @param lines string[]
local function set_text(buf, lines)
  -- 'modifiable' may be off by default.
  vim._with({ buf = buf, bo = { undolevels = -1, modifiable = true } }, function()
    api.nvim_buf_set_lines(buf, 0, -1, true, lines)
  end)
end

--- A file which open() has fetched, for the |BufReadCmd| of its |:edit|. open() fetches first, so
--- that a failed request changes nothing.
---
--- @type table<string, nvim.remotesync.Fetched>
local opening = {} -- The index is the buffer name.

--- Gets the file of a buffer name from its remote. Shows why if that fails.
---
--- @param name string
--- @param old_id string? As for `_remote_open()`.
--- @return nvim.remotesync.Fetched?
local function fetch_named(name, old_id)
  local what = name
  local ok, result = pcall(function()
    local addr, path = parse_name(name)
    what = ('%s on %s'):format(path, addr)
    return fetch(addr, path, old_id)
  end)
  if ok then
    return result
  end
  -- The address was decoded, so it can have control characters.
  util.echo_err(('cannot open %s: %s'):format(one_line(what), short_reason(result)))
end

--- @param buf integer
local function detect_filetype(buf)
  if vim.fn.exists('#filetypedetect#BufRead') == 1 then
    api.nvim_exec_autocmds('BufRead', { group = 'filetypedetect', buf = buf })
  end
end

--- Handles |BufReadCmd|: puts the file of the remote into the buffer, and starts to send its edits.
--- If that fails, a buffer which was read before keeps its text, and that counts as modified.
---
--- @param buf integer
--- @param name string
local function read(buf, name)
  local link = links[buf] --- @type nvim.remotesync.Link?
  -- Only :doautocmd reads a buffer which is still attached: there is nothing to do.
  if link and not link.unloaded_lines then
    return
  end
  -- After a rename, the text and the id of the link are of another file.
  local old = link and link.name == name and link or nil
  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].swapfile = false
  vim.bo[buf].modeline = false -- The remote must not set options.

  local file = opening[name]
  opening[name] = nil -- An autocommand can read the buffer again, which needs a new connection.
  file = file or fetch_named(name, old and old.id)
  if not file then
    -- As after a lost connection: |:write| can still save the text. If there was none, the buffer
    -- stays empty, and |:write| refuses.
    if old then
      set_text(buf, assert(old.unloaded_lines))
      attach(old)
      detect_filetype(buf)
    end
    return
  end
  file.buf = buf

  set_text(buf, vim.split(file.text, '\n'))
  local sent = api.nvim_buf_get_lines(buf, 0, -1, true)
  attach({ buf = buf, name = name, chan = file.chan, id = file.id, sent = sent })
  vim.bo[buf].modified = file.modified
  detect_filetype(buf)
end

--- Asks the remote what something else changed, and gets the file if it can go into the buffer. The
--- answers are not trusted, so they are checked.
---
--- @param link nvim.remotesync.Link
--- @param can_reload boolean The buffer may get the file.
--- @return string mark As from `_remote_check()`.
--- @return nvim.remotesync.Fetched? file
local function request_changes(link, can_reload)
  local opts = { timeout = M._check_timeout }
  local mark = vim.rpcrequest(link.chan, opts, 'nvim_exec_lua', check_code, { link.id })
  if type(mark) ~= 'string' then
    error('malformed answer from the remote', 0)
  end
  -- A removed file would empty the buffer. Nvim keeps the text of a local file, too.
  if mark == '' or mark == 'removed' or not can_reload then
    return mark
  end
  local _, path = parse_name(link.name)
  return mark, request_file(link.chan, path, link.id)
end

--- Ends the undo step, as is needed in insert mode (|undo-break|).
local function break_undo()
  vim.go.undolevels = vim.go.undolevels
end

--- Puts the file of the remote into the current buffer, which has no unsaved changes. Undo can go
--- back.
---
--- @param link nvim.remotesync.Link
--- @param file nvim.remotesync.Fetched
local function reload(link, file)
  local buf = link.buf
  -- Before the change: undo must give unsaved text.
  vim.bo[buf].modified = true
  -- So that undo of what the user types around this does not undo it too.
  break_undo()
  replace_text(buf, file.text)
  break_undo()
  link.id = file.id
  link.sent = api.nvim_buf_get_lines(buf, 0, -1, true) -- The remote has this text already.
  vim.bo[buf].modified = file.modified
end

--- Reads the file of the current buffer again if something else changed it, like 'autoread'. If
--- that would drop unsaved changes, or 'autoread' is off, warns once instead.
---
--- @param link nvim.remotesync.Link
local function check(link)
  if
    link.unloaded_lines
    or not is_remote_file(link)
    or vim.tbl_isempty(api.nvim_get_chan_info(link.chan)) -- Only |:write| and |:edit| connect.
    -- The text must not change below a command line, its preview, or a question.
    or api.nvim_get_mode().mode:find('^[cr]')
  then
    return
  end
  local can_reload = not vim.bo[link.buf].modified and vim.o.autoread
  local ok, mark, file = pcall(request_changes, link, can_reload)
  if not ok then
    -- Also after a timeout, so that a remote which does not answer is waited for only once.
    disconnect(link, 'cannot check the remote file, :write connects again')
  elseif file then
    reload(link, file)
  elseif mark ~= link.warned then
    link.warned = mark
    if mark ~= '' then
      local warning = mark == 'removed' and 'removed on the remote, :w! writes it again'
        or 'changed on the remote, :w! overwrites, :e! reads it again'
      util.notify('remotesync', warning, vim.log.levels.WARN)
    end
  end
end

--- Shows a fetched file. Lets |:edit| do that, so that windows, other buffers and autocommands
--- behave as for a local file.
---
--- @param addr string
--- @param file nvim.remotesync.Fetched
--- @return integer buf
local function show(addr, file)
  -- The encoded address has no "/", so the first one ends it. The path follows as it is.
  local name = ('remotesync://%s/%s'):format(vim.uri.encode(addr, 'rfc2396'), file.path)
  if vim.fn.bufloaded(name) == 1 then
    error('it is already open', 0)
  end
  local existed = vim.fn.bufexists(name) == 1

  opening[name] = file
  -- "silent": a long message about the file must not wait for a key.
  local ok, err = pcall(vim.cmd.edit, { name, magic = { file = false }, mods = { silent = true } })
  -- :edit runs no autocommand if called from one without "nested", or with 'eventignore'.
  if not file.buf and api.nvim_buf_get_name(0) == name then
    read(api.nvim_get_current_buf(), name)
  end
  opening[name] = nil
  if not file.buf then
    -- :edit can fail after it made the buffer. Going to that later would read it.
    if not existed and vim.fn.bufexists(name) == 1 then
      api.nvim_buf_delete(vim.fn.bufadd(name), { force = true })
    end
    error(ok and ':edit did not read the file' or err, 0)
  elseif not ok then
    -- An autocommand of the user failed. As with `:edit`, the file is open anyway.
    util.echo_err(short_reason(err))
  end
  return file.buf
end

--- Opens a file of a remote Nvim in the current window. Like |:edit|, it blocks until the file is
--- there. Raises an error if that fails, or if the file is already open.
---
--- Edits are sent to the buffer on the remote as they are made, until the local buffer is unloaded
--- or renamed. If something else changes that buffer, later edits are dropped there, without a
--- message.
---
--- |:write| saves the text to the file on the remote, and connects again if the connection is lost.
--- It fails if something else changed the text or the file there, if the remote was restarted, or
--- if the file is read-only. |:w!| overrides these.
---
--- When you come back to the buffer (|BufEnter|, |FocusGained|), the remote is asked whether
--- something else changed the file or its text. If so, the buffer gets the new text, or, if you
--- have unsaved changes or 'autoread' is off, you are warned. If the remote does not answer in
--- time, the connection is closed, and |:write| connects again.
---
--- |:edit| reads the file again. With "!" it also drops your changes on the remote, unless
--- something else changed the text there. Then both stay.
---
--- @param addr string Absolute socket path of the remote server.
--- @param path string File on the remote: absolute, `~`, or relative to the remote's cwd.
--- @return integer buf
function M.open(addr, path)
  local file --- @type nvim.remotesync.Fetched?
  local ok, result = pcall(function()
    file = fetch(addr, path)
    return show(addr, file)
  end)
  if not ok then
    if file then
      vim.fn.chanclose(file.chan)
    end
    error(('cannot open %s on %s: %s'):format(path, addr, short_reason(result)), 0)
  end
  return result
end

local group = api.nvim_create_augroup('nvim.remotesync', { clear = true })
util.nvim_on('BufReadCmd', group, { pattern = 'remotesync://*' }, function(ev)
  read(ev.buf, ev.match)
end)
-- For all remote names: |:write| to the name of another remote file must be refused.
util.nvim_on('BufWriteCmd', group, { pattern = 'remotesync://*' }, on_write)
util.nvim_on('BufWipeout', group, {}, function(ev)
  links[ev.buf] = nil
end)
local is_check_scheduled = false
util.nvim_on({ 'BufEnter', 'FocusGained' }, group, {}, function()
  -- Later, and once: for the buffer where the user stays, not one which is still being read, or
  -- only passed by, as with |:bufdo|.
  if not is_check_scheduled then
    is_check_scheduled = true
    vim.schedule(function()
      is_check_scheduled = false
      local link = links[api.nvim_get_current_buf()]
      if link then
        check(link)
      end
    end)
  end
end)

-- The remote side. Everything below runs in the remote Nvim, called through RPC.

--- The remote buffer which one local buffer edits.
---
--- @class (private) nvim.remotesync.Target
--- @field buf integer
--- @field name string Name of `buf` when it was opened. A renamed buffer is another file.
--- @field tick integer? 'changedtick' after the last edit or save. Nil once an edit was dropped, or
--- a save which needed "!" did not finish.
--- @field chan integer The newest local channel. What older ones deliver late is refused.
--- @field was_clean boolean? `buf` had no unsaved changes at the open, or was saved since.

--- The index is the id, which is random: after a restart it must not name another file.
local targets = {} --- @type table<string, nvim.remotesync.Target>

--- Hash of the file when a buffer was last read from it or saved to it. File times are too coarse
--- on some systems to notice every change. "" from a save which needed "!" until it succeeds.
local hashes = {} --- @type table<integer, string>

--- Gets the hash of a file. Raises an error for anything but a readable regular file or a missing
--- one.
---
--- @param name string
--- @return string hash "missing" if there is no file.
local function hash_file(name)
  local stat, _, stat_err = vim.uv.fs_stat(name)
  if stat_err == 'ENOENT' then
    return 'missing'
  end
  -- Reading a named pipe can block.
  if not stat or stat.type ~= 'file' or not vim.uv.fs_access(name, 'R') then
    error('not a readable file', 0)
  end
  return vim.fn.sha256(vim.fn.readblob(name))
end

--- @param buf integer
--- @return string text Lines joined by "\n".
local function get_text(buf)
  return table.concat(api.nvim_buf_get_lines(buf, 0, -1, true), '\n')
end

--- Checks if a buffer has the text of a file. If the file is not UTF-8 with "\n" after each line,
--- the answer is always no. Then it is read again at each open, and another local Nvim which has it
--- open needs "!" to save.
---
--- @param buf integer
--- @param hash string Of the file.
--- @return boolean
local function has_text(buf, hash)
  local text = get_text(buf)
  return hash == vim.fn.sha256(text .. '\n')
    or text == '' and (hash == 'missing' or hash == vim.fn.sha256(''))
end

--- Checks that autocommands did not close or rename a buffer.
---
--- @param buf integer
--- @param name string
--- @return boolean
local function is_open(buf, name)
  return api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_name(buf) == name
end

--- Loads a file into a buffer. A loaded buffer is kept if it has unsaved changes, or if it has the
--- text of the file and the file did not change since it was last seen.
---
--- @param name string
--- @return integer buf
local function load(name)
  if vim._core.path_is_url(name) then -- Loading it can run commands.
    error('not a readable file', 0)
  end
  local hash = hash_file(name)
  local buf = vim.fn.bufadd(name)
  if vim.bo[buf].modified then
    -- Keep the old hash with the unsaved text: saving must notice that the file changed.
    hashes[buf] = hashes[buf] or hash
    return buf
  end

  local buf_name = api.nvim_buf_get_name(buf) -- Not always `name`: there may be links to the file.
  local is_loaded = api.nvim_buf_is_loaded(buf)
  -- A file which changed since it was last seen is loaded again, even if the text fits: a local
  -- Nvim which has it open must notice. A deleted empty file is such a case.
  local is_changed = hashes[buf] and hashes[buf] ~= hash
  if not is_loaded or is_changed or not has_text(buf, hash) then
    -- Nobody may be there to answer a question about a swap file ("A"), or to confirm a long
    -- message.
    local context = { go = { shortmess = vim.go.shortmess .. 'A' }, silent = true }
    local ok, err = pcall(vim._with, context, function()
      if is_loaded then
        vim._with({ buf = buf }, vim.cmd.edit)
      else
        vim.fn.bufload(buf)
      end
    end)
    -- If an autocommand failed, the text is what counts, as with `:edit`.
    if not is_open(buf, buf_name) or not (ok or has_text(buf, hash)) then
      error(ok and 'an autocommand on the remote closed or renamed the buffer' or err, 0)
    end
  end
  hashes[buf] = hash
  return buf
end

--- Checks that nothing but the edits of one local Nvim changed the remote buffer.
---
--- @param target nvim.remotesync.Target
--- @return boolean
local function is_buf_unchanged(target)
  return is_open(target.buf, target.name)
    and api.nvim_buf_get_changedtick(target.buf) == target.tick
end

--- Checks that nothing else changed the text or the file since it was last read or saved.
---
--- @param target nvim.remotesync.Target
--- @return boolean
local function is_current(target)
  return is_buf_unchanged(target) and hashes[target.buf] == hash_file(target.name)
end

--- Gets the text of a file, loading it if needed.
---
--- @param path string
--- @param chan integer The local channel.
--- @param old_id string? If the local buffer reads the file again: the id which it had.
--- @return nvim.remotesync.File
function M._remote_open(path, chan, old_id)
  local old = targets[old_id]
  if old then
    if chan < old.chan then
      error('this connection was replaced', 0) -- A late request: nobody waits for the answer.
    end
    old.chan = chan -- Edits which arrive late, over the replaced connection, are dropped.
    -- Reading again drops unsaved changes which only that local buffer made.
    if old.was_clean and is_buf_unchanged(old) then
      vim.bo[old.buf].modified = false
    end
  end
  local buf = load(vim.fn.fnamemodify(path, ':p'))
  local name = api.nvim_buf_get_name(buf)
  local id = vim.text.hexencode(assert(vim.uv.random(16)))
  targets[id] = {
    buf = buf,
    name = name,
    tick = api.nvim_buf_get_changedtick(buf),
    chan = chan,
    was_clean = not vim.bo[buf].modified,
  }
  return {
    id = id,
    path = name,
    text = get_text(buf),
    modified = vim.bo[buf].modified,
  }
end

--- Applies one edit from a local Nvim. Later edits build on it, so if it cannot be applied, or
--- something else changed the text, this and all later ones are dropped.
---
--- @param id string
--- @param chan integer The local channel.
--- @param first integer Range as in |nvim_buf_set_lines()|.
--- @param last integer
--- @param lines string[]
function M._remote_edit(id, chan, first, last, lines)
  local target = targets[id]
  -- A connection which was replaced can still deliver edits. The save over the new one had them.
  if target.chan ~= chan then
    return
  end
  if
    is_buf_unchanged(target) and pcall(api.nvim_buf_set_lines, target.buf, first, last, true, lines)
  then
    -- Not the new 'changedtick', which also counts what an autocommand changed meanwhile.
    target.tick = assert(target.tick) + 1
  else
    target.tick = nil
  end
end

--- Gets a mark of what something else changed since a target was last read or saved.
---
--- @param id string
--- @return string mark "" if nothing changed, "removed" if the file was. Else it is different for
--- each change.
function M._remote_check(id)
  local target = targets[id]
  if not target or is_current(target) then
    return ''
  end
  local hash = hash_file(target.name)
  -- "removed": reading it would empty the local buffer, unless the remote has unsaved text which is
  -- not ours. ('modified' alone does not tell: Nvim can set it when it notices that a file is
  -- gone.)
  if
    hash == 'missing'
    and (is_buf_unchanged(target) or vim.fn.getbufvar(target.buf, '&modified') ~= 1)
  then
    return 'removed'
  end
  -- Not the 'changedtick' while only the file changed: edits still arrive, and raise it.
  local tick = is_buf_unchanged(target) and '' or vim.fn.getbufvar(target.buf, 'changedtick')
  return ('%s %s'):format(hash, tick)
end

--- Saves `lines` to the file. They are the whole text, so it does not matter which edits arrived.
--- Raises an error if that fails, or, unless `force`, if the file is read-only or something else
--- changed the text or the file.
---
--- @param id string
--- @param chan integer The local channel.
--- @param path string For a remote which was restarted, and so does not know `id`.
--- @param lines string[]
--- @param force boolean
--- @return nvim.remotesync.Saved
function M._remote_save(id, chan, path, lines, force)
  local target = targets[id]
  -- A replaced connection can still deliver an old save. Channel numbers only grow.
  if target and chan < target.chan then
    error('this connection was replaced', 0)
  end
  local was_current = target and is_current(target)
  if not was_current then
    if not force then
      local reason = target and 'something else changed it on the remote'
        or 'the remote no longer knows this buffer'
      error(reason .. ' (use :w! to overwrite)', 0)
    end
    local buf = load(target and target.name or path) -- It may have been closed.
    -- A new one: the path may have become a link, and the buffer may have been loaded anew.
    target = { buf = buf, name = api.nvim_buf_get_name(buf), chan = chan }
    targets[id] = target
    -- If this save fails, the next one needs "!" again, also after opening or reading anew.
    hashes[buf] = ''
  end
  target.chan = chan

  local buf = target.buf
  local is_readonly = vim.bo[buf].readonly
    or (vim.uv.fs_stat(target.name) and not vim.uv.fs_access(target.name, 'W'))
  if is_readonly and not force then
    error('the file is read-only (use :w! to override)', 0)
  end

  local first, last, changed = diff(api.nvim_buf_get_lines(buf, 0, -1, true), lines)
  api.nvim_buf_set_lines(buf, first, last, true, changed)
  -- Without "!" it can ask a question, and nobody may be there to answer.
  local ok, err = pcall(vim._with, { buf = buf, silent = true }, function()
    vim.cmd.write({ bang = true })
  end)
  -- Autocommands can have closed or renamed the buffer, or wiped it out.
  if not is_open(buf, target.name) then
    error(ok and 'the remote buffer was closed or has another name' or err, 0)
  end
  -- Also after a failure, unless "!" was needed: what this save changed does not count as a change
  -- by something else.
  if was_current or ok and not vim.bo[buf].modified then
    target.tick = api.nvim_buf_get_changedtick(buf)
    local hash = hash_file(target.name)
    -- A failed save can leave the change of another program in the file. That one must not count as
    -- seen.
    if ok or has_text(buf, hash) then
      hashes[buf] = hash
    end
  end
  if not ok then
    error(err, 0)
  elseif vim.bo[buf].modified then
    error('the remote buffer still has unsaved changes (is a character not in its encoding?)', 0)
  end
  target.was_clean = true
  local text = get_text(buf)
  return {
    size = vim.fn.getfsize(target.name),
    text = text ~= table.concat(lines, '\n') and text or nil,
  }
end

return M
