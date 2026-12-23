--- Edits a file of another ("remote") Nvim in this ("local") one, and browses its directories. The
--- remote needs no setup: the local side calls the `_remote_` functions of this module there,
--- through RPC.
---
--- The remote is not trusted: it must not be able to run code here, nor to read or change anything
--- but the buffers of its files and listings.

local api = vim.api
local diagnostic = require('nvim.remotesync.diagnostic')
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

--- A directory on the remote.
---
--- @class (private) nvim.remotesync.Dir
--- @field path string Absolute path on the remote, ends in "/".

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

--- Gets a file from the remote. The answer is not trusted, so it is checked here. For a directory
--- it is only the path, which ends in "/".
---
--- @param chan integer
--- @param path string
--- @param old_id string? As for `_remote_open()`.
--- @return nvim.remotesync.Fetched|nvim.remotesync.Dir
local function request_file(chan, path, old_id)
  local opts, args = { timeout = M._timeout }, { path, chan, old_id }
  local file = vim.rpcrequest(chan, opts, 'nvim_exec_lua', open_code, args)
  if type(file) ~= 'table' or type(file.path) ~= 'string' then
    error('malformed answer from the remote', 0)
  end
  -- A remote-chosen path becomes a buffer name, which Nvim treats as a file path. Refuse
  -- characters which are unsafe there.
  if file.path:find('`') or one_line(file.path) ~= file.path then
    error('not a valid path', 0)
  end
  -- A file which is read again is never listed.
  if not old_id and file.path:find('/$') then
    return { path = file.path }
  end
  if
    type(file.id) ~= 'string'
    or type(file.text) ~= 'string'
    or type(file.modified) ~= 'boolean'
  then
    error('malformed answer from the remote', 0)
  end
  -- Only the checked fields: the others of `Fetched` are ours.
  return { id = file.id, path = file.path, text = file.text, modified = file.modified, chan = chan }
end

--- @param addr string
--- @return integer chan
local function connect(addr)
  if vim.startswith(addr, 'ssh://') then
    addr = require('nvim.remotesync.ssh').get_sock(addr)
  end
  -- "trust": reject API calls from the remote, which could run any code.
  return vim.fn.sockconnect('pipe', addr, { rpc = true, trust = false })
end

--- Connects to a remote and gets a file from it. Only a file keeps the connection.
---
--- @param addr string
--- @param path string
--- @param old_id string? As for `_remote_open()`.
--- @return nvim.remotesync.Fetched|nvim.remotesync.Dir
local function fetch(addr, path, old_id)
  local chan = connect(addr)
  local ok, file = pcall(request_file, chan, path, old_id)
  if not (ok and file.id) then
    vim.fn.chanclose(chan)
  end
  if not ok then
    error(file, 0)
  end
  --- @cast file -string
  return file
end

--- Takes a buffer name apart.
---
--- @param name string "remotesync://<encoded address>/<absolute path>", or
--- "ssh://[user@]host[:port]/<path>", where "/~/" is the home directory there.
--- @return string addr
--- @return string path
local function parse_name(name)
  if vim.startswith(name, 'ssh://') then
    local addr, path = name:match('^(ssh://[^/]*)(.*)$') -- get_sock() checks the address.
    -- Without a path: the home directory.
    return assert(addr), path == '' and '~' or (assert(path):gsub('^/~', '~'))
  end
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
--- @field changed boolean? The buffer changed since it was last compared.
--- @field warned boolean? A warning was shown. Cleared once the buffer is up to date again.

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
  link.changed = false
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
      link.changed = true
      if not is_scheduled then
        is_scheduled = true
        vim.schedule(function()
          is_scheduled = false
          if link.changed then -- A request to a language server may have compared already.
            send_changes(link)
          end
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
    local first, last, changed = diff(lines, vim.split(saved.text, '\n'))
    vim._with({ buf = buf, bo = { modifiable = true } }, function()
      api.nvim_buf_set_lines(buf, first, last, true, changed)
    end)
  end
  link.sent = api.nvim_buf_get_lines(buf, 0, -1, true)
  vim.bo[buf].modified = false
  link.warned = nil
  diagnostic.attach(buf, addr, link.chan, link.id)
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
  local path = ev.match:gsub('^remotesync://[^/]*/', ''):gsub('^ssh://[^/]*', ''):gsub('^/~', '~')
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
  -- 'modifiable' may be off by default. "lockmarks": marks stay in their lines when a file is read
  -- again.
  vim._with({ buf = buf, lockmarks = true, bo = { undolevels = -1, modifiable = true } }, function()
    api.nvim_buf_set_lines(buf, 0, -1, true, lines)
  end)
end

--- A file which open() has fetched, for the |BufReadCmd| of its |:edit|. open() fetches first, so
--- that a failed request changes nothing.
---
--- @type table<string, nvim.remotesync.Fetched>
local opening = {} -- The index is the buffer name.

--- Calls `request` with the address and path of a buffer name.
---
--- @generic T
--- @param name string
--- @param request fun(addr: string, path: string): T
--- @return T? result
--- @return string? errmsg Says which path on which server, and why.
local function request_named(name, request)
  local what = name
  local ok, result = pcall(function()
    local addr, path = parse_name(name)
    what = ('%s on %s'):format(path, addr)
    return request(addr, path)
  end)
  if ok then
    return result
  end
  -- The address was decoded, so it can have control characters.
  return nil, ('cannot open %s: %s'):format(one_line(what), short_reason(result))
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
  -- |:edit| in a listing: the directory browser lists it again itself.
  if vim.b[buf].nvim_dir then
    return
  end
  local link = links[buf] --- @type nvim.remotesync.Link?
  -- Only :doautocmd reads a buffer which is still attached: there is nothing to do.
  if link and not link.unloaded_lines then
    return
  end
  if name:find('^%a+://[^/]+/.*/$') then -- The path ends in "/".
    require('nvim.remotesync.dir').list(buf, name)
    return
  end
  -- After a rename, the text and the id of the link are of another file.
  local old = link and link.name == name and link or nil
  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].swapfile = false
  vim.bo[buf].modeline = false -- The remote must not set options.

  local file = opening[name] --- @type (nvim.remotesync.Fetched|nvim.remotesync.Dir)?
  local err --- @type string?
  opening[name] = nil -- An autocommand can read the buffer again, which needs a new connection.
  if not file then
    file, err = request_named(name, function(addr, path)
      return fetch(addr, path, old and old.id)
    end)
  end
  -- A directory whose name does not end in "/", for example a typed one.
  if file and not file.id then
    require('nvim.remotesync.dir').list(buf, name)
    return
  end
  require('nvim.remotesync.dir').map_parent(buf, name)
  if not file then
    -- "_truncate": do not wait for a key.
    api.nvim_echo({ { assert(err) } }, true, { err = true, _truncate = true })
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
  diagnostic.attach(buf, (parse_name(name)), file.chan, file.id)
  vim.bo[buf].modified = file.modified
  detect_filetype(buf)
end

--- Runs |:edit| which shows the remote file or directory `name`, and reads it if |:edit| ran no
--- |BufReadCmd|: while an autocommand waits, in one without "nested", or with 'eventignore'. The
--- buffer would be empty then.
---
--- @param name string
--- @param opts table For `vim.cmd.edit()`.
--- @return boolean ok
--- @return any err
local function edit_and_read(name, opts)
  local ok, err = pcall(vim.cmd.edit, opts)
  if api.nvim_buf_get_name(0) == name then
    read(api.nvim_get_current_buf(), name) -- Does nothing if |BufReadCmd| did.
  end
  return ok, err
end

--- The warnings for the states which `_remote_check()` returns if something changed.
local check_warnings = {
  changed = 'changed on the remote, :w! overwrites, :e! reloads',
  missing = 'does not exist on the remote, :w! writes it',
}

--- Reads the current buffer again with |:edit|, and keeps the views of its windows.
local function read_again()
  local buf = api.nvim_get_current_buf()
  local views = {} --- @type table<integer, vim.fn.winsaveview.ret>
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    views[win] = api.nvim_win_call(win, vim.fn.winsaveview)
  end
  -- "lockmarks": else :edit drops the marks before set_text() can keep them.
  local ok, err =
    edit_and_read(api.nvim_buf_get_name(buf), { mods = { silent = true, lockmarks = true } })
  -- Autocommands can have closed some of the windows.
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if views[win] then
      api.nvim_win_call(win, function()
        vim.fn.winrestview(views[win])
      end)
    end
  end
  if not ok then
    util.echo_err(short_reason(err))
  end
end

--- Asks the remote whether something else changed the file or the text of the current buffer. If
--- so, reads it again with |:edit|, like 'autoread'. Only warns, once until the buffer is up to
--- date again, if it is modified, 'autoread' is off or there is no file. Without a usable answer,
--- closes the connection.
local function check()
  local link = links[api.nvim_get_current_buf()]
  if
    not link
    or link.unloaded_lines
    or not is_remote_file(link)
    or vim.tbl_isempty(api.nvim_get_chan_info(link.chan)) -- Only |:write| and |:edit| connect.
    -- In other modes the user would have to wait while typing.
    or api.nvim_get_mode().mode ~= 'n'
  then
    return
  end
  local opts = { timeout = M._check_timeout }
  local ok, state = pcall(vim.rpcrequest, link.chan, opts, 'nvim_exec_lua', check_code, { link.id })
  if not ok or (state ~= '' and not check_warnings[state]) then
    -- Also after a timeout, so that a remote which does not answer is waited for only once.
    disconnect(link, 'cannot check the remote file, :write connects again')
  elseif state == '' then
    link.warned = nil
  -- Asked only now: other callbacks run while the request waits.
  elseif api.nvim_get_current_buf() ~= link.buf or not is_remote_file(link) then
    return -- The user is no longer at this file.
  elseif state == 'changed' and not vim.bo.modified and vim.o.autoread then
    read_again()
  elseif not link.warned then
    link.warned = true
    util.notify('remotesync', check_warnings[state], vim.log.levels.WARN)
  end
end

--- @param addr string
--- @param path string Absolute path on the remote.
--- @return string name Of the buffer.
local function name_of(addr, path)
  if vim.startswith(addr, 'ssh://') then
    -- The remote chose the path: without a "/" it would continue the host.
    if path:sub(1, 1) ~= '/' then
      error('not a valid path', 0)
    end
    return addr .. path
  end
  -- The encoded address has no "/", so the first one ends it. The path follows as it is.
  return ('remotesync://%s/%s'):format(vim.uri.encode(addr, 'rfc2396'), path)
end

--- Shows a fetched file. Lets |:edit| do that, so that windows, other buffers and autocommands
--- behave as for a local file.
---
--- @param addr string
--- @param file nvim.remotesync.Fetched
--- @return integer buf
local function show(addr, file)
  local name = name_of(addr, file.path)
  if vim.fn.bufloaded(name) == 1 then
    error('it is already open', 0)
  end
  local existed = vim.fn.bufexists(name) == 1

  opening[name] = file
  -- "silent": a long message about the file must not wait for a key.
  local opts = { name, magic = { file = false }, mods = { silent = true } }
  local ok, err = edit_and_read(name, opts)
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

--- Opens a file or directory of a remote Nvim in the current window. Like |:edit|, it blocks until
--- it is there. Raises an error if that fails, or if the file is already open.
---
--- A directory is listed as |dir| lists local ones. `:edit remotesync://<address>/<absolute path>`
--- does the same as this, with the "/" of the address percent-encoded. A directory which was listed
--- before and cannot be listed again keeps its entries, with a message only.
---
--- Edits are sent to the buffer on the remote as they are made, until the local buffer is unloaded
--- or renamed. If something else changes that buffer, later edits are dropped there, without a
--- message.
---
--- |:write| saves the text to the file on the remote, and connects again if the connection is lost.
--- It fails if something else changed the text or the file there, if the remote was restarted, or
--- if the file is read-only. |:w!| overrides these.
---
--- When you come back to the buffer in Normal mode (|BufEnter|, |FocusGained|), the remote is asked
--- whether something else changed the file or its text. If so, the buffer is read again as with
--- |:edit|, or, if the buffer is modified, 'autoread' is off or the file does not exist, you are
--- warned. If the remote does not answer in time, or its answer cannot be used, the connection is
--- closed, and |:write| connects again.
---
--- The diagnostics of the remote for the file, |vim.diagnostic|, are shown in the buffer while it
--- is connected. Each language server which the remote has for the file appears as an LSP client
--- "remote:<name>", for hover, going to definitions, completion, signature help, semantic tokens
--- and highlighting. What edits, such as rename, is not offered.
---
--- |:edit| reads the file again. With "!" it also drops your changes on the remote, unless
--- something else changed the text there. Then both stay.
---
--- @param addr string Absolute socket path of the remote server, or `ssh://[user@]host[:port]`,
--- which connects by itself. So does `:edit ssh://[user@]host[:port]/<path>`.
--- @param path string On the remote: absolute, `~`, or relative to the remote's cwd.
--- @return integer buf
function M.open(addr, path)
  local file --- @type (nvim.remotesync.Fetched|nvim.remotesync.Dir)?
  local ok, result = pcall(function()
    file = fetch(addr, path)
    if not file.id then
      return require('nvim.remotesync.dir').visit(name_of(addr, file.path))
    end
    return show(addr, file)
  end)
  if not ok then
    if file and file.chan then
      vim.fn.chanclose(file.chan)
    end
    error(('cannot open %s on %s: %s'):format(path, addr, short_reason(result)), 0)
  end
  return result
end

--- For nvim.remotesync.lsp: calls a function of the remote, which gets the id of the remote buffer
--- and `chan` first, after the edits made so far. Does not wait.
---
--- @param buf integer
--- @param chan integer The channel of the edits which the caller knows.
--- @param code string
--- @return boolean sent
function M._notify(buf, chan, code, ...)
  local link = links[buf]
  if not link or link.chan ~= chan then
    return false
  end
  -- The scheduled comparison may not have run yet.
  if link.changed then
    send_changes(link)
  end
  local args = { link.id, chan, ... }
  return link.sent ~= nil and pcall(vim.rpcnotify, chan, 'nvim_exec_lua', code, args)
end

--- For nvim.remotesync.lsp: what the buffers of other files of the remote of `buf` are called.
---
--- @param buf integer
--- @param home string The home directory on the remote.
--- @return fun(path: string): string # Gets an absolute path on the remote.
function M._namer(buf, home)
  local name = links[buf].name
  local addr, own_path = parse_name(name)
  if own_path:sub(1, 1) == '~' then
    -- A file has one buffer only if its name is always written with the "~".
    return function(path)
      local in_home = vim.startswith(path, home .. '/')
      return in_home and addr .. '/~' .. path:sub(#home + 1) or addr .. path
    end
  end
  local prefix = name:sub(1, -#own_path - 1)
  return function(path)
    return prefix .. path
  end
end

-- For the autocommands of runtime/plugin/remotesync.lua.
M._read, M._write = read, on_write
-- For nvim.remotesync.dir.
M._connect, M._request_named, M._edit_and_read = connect, request_named, edit_and_read
M._one_line, M._short_reason = one_line, short_reason

local group = api.nvim_create_augroup('nvim.remotesync.links', { clear = true })
util.nvim_on('BufWipeout', group, {}, function(ev)
  links[ev.buf] = nil
end)
local is_checking = false
util.nvim_on({ 'BufEnter', 'FocusGained' }, group, {}, function()
  -- Later, and once: for the buffer where the user stays, not one which is still being read, or
  -- only passed by, as with |:bufdo|. The |BufEnter| of the check's own |:edit| starts no other.
  if not is_checking then
    is_checking = true
    vim.schedule(function()
      check()
      is_checking = false
    end)
  end
end)
-- open() needs them also if plugins were not loaded, as with --noplugin.
vim.cmd.runtime('plugin/remotesync.lua')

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
local function is_up_to_date(target)
  return is_buf_unchanged(target) and hashes[target.buf] == hash_file(target.name)
end

--- Gets the text of a file, loading it if needed. For a directory, gets only its path, which ends
--- in "/".
---
--- @param path string
--- @param chan integer The local channel.
--- @param old_id string? If the local buffer reads the file again: the id which it had.
--- @return nvim.remotesync.File|nvim.remotesync.Dir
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
  local full_path = vim.fn.fnamemodify(path, ':p') -- Ends in a separator for a directory.
  local separator_at_end = vim.fn.has('win32') == 1 and '[/\\]$' or '/$'
  if not old_id and path ~= '' and full_path:find(separator_at_end) then
    -- Fail here, before open() has changed anything.
    if not vim.uv.fs_access(full_path, 'R') then
      error('not a readable directory', 0)
    end
    return { path = (vim.fs.normalize(full_path, { plain = true }):gsub('/?$', '/', 1)) }
  end
  local buf = load(full_path)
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

--- @param id string
--- @param chan integer? The local channel, to get it only if it has the text which that one sent.
--- @return integer? buf The buffer of an entry, unless it was closed or renamed.
function M._remote_buf(id, chan)
  local target = targets[id]
  if
    target
    and is_open(target.buf, target.name)
    and (not chan or target.chan == chan and is_buf_unchanged(target))
  then
    return target.buf
  end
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

--- Checks what something else changed since a target was last read or saved.
---
--- @param id string
--- @return ''|'changed'|'missing' state "" if the buffer is up to date, or `id` is unknown (after
--- a restart of the remote). "missing" if it is not up to date, and there is no file.
function M._remote_check(id)
  local target = targets[id]
  if not target or is_up_to_date(target) then
    return ''
  end
  return hash_file(target.name) == 'missing' and 'missing' or 'changed'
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
  local was_up_to_date = target and is_up_to_date(target)
  if not was_up_to_date then
    if not force then
      local reason = target and 'something else changed it on the remote'
        or 'the remote no longer knows this buffer'
      error(reason .. ' (use :w! to overwrite)', 0)
    end
    local buf = load(target and target.name or vim.fn.fnamemodify(path, ':p')) -- It may be closed.
    target = target or { name = api.nvim_buf_get_name(buf) }
    target.buf = buf
    -- If this save fails, the next one needs "!" again, also after opening or reading anew.
    hashes[buf] = ''
    target.tick = nil -- It may be a new buffer, whose 'changedtick' says nothing yet.
    targets[id] = target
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
  if was_up_to_date or ok and not vim.bo[buf].modified then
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
