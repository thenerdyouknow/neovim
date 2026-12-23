--- Lists directories of the remote with Nvim's directory browser. The buffer names which this
--- module makes for them end in "/".

local api = vim.api
local util = require('vim._core.util')
local remotesync = require('nvim.remotesync')

local M = {}

local list_code = "return require('nvim.remotesync.dir')._remote_list(...)"

--- Checks the entries of a directory. A name is added to the path of the directory and shown as one
--- line, so entries with other names are left out.
---
--- @param entries any
--- @return nvim.dir.Entry[]
local function check_entries(entries)
  if type(entries) ~= 'table' then
    error('malformed answer from the remote', 0)
  end
  local checked = {} --- @type nvim.dir.Entry[]
  for _, entry in ipairs(entries) do
    if type(entry) ~= 'table' or type(entry.name) ~= 'string' or type(entry.dir) ~= 'boolean' then
      error('malformed answer from the remote', 0)
    end
    local name = entry.name
    local is_dots = name == '.' or name == '..'
    -- No "`" either: a path with one is refused.
    if
      name ~= ''
      and not is_dots
      and not name:find('[/`]')
      and remotesync._one_line(name) == name
    then
      checked[#checked + 1] = { name = name, dir = entry.dir }
    end
  end
  return checked
end

--- @param addr string
--- @param path string
--- @return nvim.dir.Entry[]
local function request_entries(addr, path)
  local chan = remotesync._connect(addr)
  local opts = { timeout = remotesync._timeout }
  local ok, answer = pcall(vim.rpcrequest, chan, opts, 'nvim_exec_lua', list_code, { path })
  vim.fn.chanclose(chan)
  if not ok then
    error(answer, 0)
  end
  return check_entries(answer)
end

--- Goes to the buffer of a remote file or directory, as |:edit| does. A directory which was listed
--- before is listed anew.
---
--- @param name string Of the buffer.
--- @param select string? Line of a listing where the cursor goes.
--- @return integer buf
function M.visit(name, select)
  local is_loaded = vim.fn.bufloaded(name) == 1
  -- As for local files: from a listing, the alternate file stays.
  local mods = { silent = true, keepalt = vim.b.nvim_dir ~= nil }
  local opts = { name, magic = { file = false }, mods = mods }
  if vim.b.nvim_dir and api.nvim_buf_get_name(0) == name then
    require('nvim.dir')._reload() -- Not also |:edit|, which would list it too.
  elseif is_loaded then
    vim.cmd.edit(opts)
    require('nvim.dir')._reload() -- Does nothing if the buffer is no listing.
  else
    local ok, err = remotesync._edit_and_read(name, opts)
    if not ok then
      error(err, 0)
    end
  end
  if select then
    vim.fn.search([[\C\V\^]] .. vim.fn.escape(select, [[\]]) .. [[\$]], 'cw')
  end
  return api.nvim_get_current_buf()
end

--- @param name string
--- @param select string?
local function try_visit(name, select)
  local ok, err = pcall(M.visit, name, select)
  if not ok then
    util.echo_err(remotesync._short_reason(err))
  end
end

--- Opens the directory of a remote file or directory, with the cursor on it.
---
--- @param name string Of its buffer.
local function open_parent(name)
  local server, path = name:match('^(remotesync://[^/]+/)(.+)$')
  if not path then
    server, path = name:match('^(ssh://[^/]+)(/.+)$')
  end
  if not path then
    return
  end
  path = path:gsub('(.)[/\\]+$', '%1')
  local entry = vim.fs.basename(path) .. (vim.b.nvim_dir and '/' or '')
  try_visit(server .. vim.fs.dirname(path):gsub('/?$', '/', 1), entry)
end

--- Lists the directory in the buffer, when it is read.
---
--- @param buf integer
--- @param name string
function M.list(buf, name)
  require('nvim.dir').open(buf, name, {
    list = function(_, dir_name, cb)
      local entries, err = remotesync._request_named(dir_name, request_entries)
      cb(err, entries)
      -- The browser sets 'buflisted'. One for each visited directory would pile up.
      vim.bo[buf].buflisted = false
    end,
    open = function(_, dir_name, entry)
      -- "ssh://host" alone is the home directory, "ssh://host/" is the root.
      dir_name = dir_name:gsub('^ssh://[^/]+$', '%0/~')
      -- A typed name need not end in "/". Not joinpath(), which would join the "//" of the name.
      local prefix = dir_name:find('/$') and dir_name or dir_name .. '/'
      try_visit(prefix .. entry.name .. (entry.dir and '/' or ''))
    end,
    open_parent = function(_, dir_name)
      open_parent(dir_name)
    end,
    init = function()
      vim.bo[buf].filetype = 'directory'
      local dir = require('nvim.dir')
      for lhs, cmd in pairs({ a = 'vsplit', o = 'split' }) do
        local plug = ('<Plug>(nvim-dir-%s)'):format(cmd)
        vim.keymap.set('n', plug, function()
          dir._open_entry(cmd)
        end, { buffer = buf, silent = true, desc = 'Open directory entry in a split' })
        dir._map(buf, lhs, plug)
      end
    end,
  })
end

--- Lets |nvim-dir-up| in the buffer of a remote file open its directory on the remote. "-" does the
--- same, unless the user has mapped it.
---
--- @param buf integer
--- @param name string
function M.map_parent(buf, name)
  vim.keymap.set('n', '<Plug>(nvim-dir-up)', function()
    open_parent(name)
  end, { buffer = buf, silent = true, desc = 'Open parent directory' })
  require('nvim.dir')._map(buf, '-', '<Plug>(nvim-dir-up)')
end

-- The remote side.

--- Lists a directory, as |dir| does a local one.
---
--- @param path string
--- @return nvim.dir.Entry[]
function M._remote_list(path)
  local entries --- @type nvim.dir.Entry[]?
  -- "~" in a name of ssh://.
  require('nvim.dir.fs').list(0, vim.fn.fnamemodify(path, ':p'), function(err, result)
    if err then
      error(err, 0)
    end
    entries = result
  end)
  return assert(entries)
end

return M
