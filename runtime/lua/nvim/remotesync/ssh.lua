--- Reaches the Nvim of another machine for |remotesync|: an `ssh://[user@]host[:port]` address
--- becomes a local socket, forwarded over SSH to one Nvim server per user which stays running
--- there.
---
--- All of ssh_config applies, except that connections are not shared: each tunnel ends with its
--- process. Nothing but the checked parts of the address goes on the command line of `ssh`, and the
--- paths of files never do: they are only sent through RPC.

local api = vim.api
local net_ssh = require('vim.net._ssh')
local nvim_on = require('vim._core.util').nvim_on

local M = {}

--- Time limit for each step of connecting, in milliseconds. Tests shorten it.
M._timeout = 30000

--- How long the server stays without a client, in milliseconds.
local idle_limit = 8 * 60 * 60 * 1000

--- Runs on the other machine, read by `sh` from stdin, so that the login shell there may be any.
--- $PATH is that of a login shell: language servers of the user must be found there.
local start_script = [[
path=$("${SHELL:-/bin/sh}" -lc env </dev/null 2>/dev/null | sed -n 's/^PATH=//p' | tail -n 1)
PATH=${path:-$PATH}
export PATH
if ! nvim=$(command -v nvim); then
  echo 'no "nvim" in the $PATH of a login shell there' >&2
  exit 1
fi
# A build which is not installed does not find its runtime files by itself.
src=$(readlink -f "$nvim")
src=${src%/build/bin/nvim}
if [ -z "$VIMRUNTIME" ] && [ -d "$src/runtime" ]; then
  export VIMRUNTIME="$src/runtime"
fi
exec nvim --clean --headless -i NONE "+lua local ok, ssh = pcall(require, 'nvim.remotesync.ssh') \
  if ok then ssh._serve() else io.stderr:write('\nthe Nvim there has no remotesync module\n') end" \
  +qa! </dev/null
]]

--- @class (private) nvim.remotesync.Tunnel
--- @field proc vim.SystemObj
--- @field sock string The local end.

local tunnels = {} --- @type table<string, nvim.remotesync.Tunnel> The index is the address.

--- @class (private) nvim.remotesync.Uri : vim.Uri
--- @field host string
--- @field config string? Cache of `_ssh`.

--- Takes an address apart. It can come from a file or a link, so only plain names pass: `ssh` can
--- hand them to a shell (`ProxyCommand` with `%h`).
---
--- @param addr string "ssh://[user@]host[:port]"
--- @return nvim.remotesync.Uri
local function parse_addr(addr)
  local rest = addr:sub(#'ssh://' + 1)
  local user, after_user = rest:match('^([A-Za-z0-9_][A-Za-z0-9_.%-]*)@(.*)$')
  rest = after_user or rest
  local host, tail = rest:match('^%[([0-9A-Fa-f:][0-9A-Fa-f:.]*)%](.*)$')
  if not host then
    host, tail = rest:match('^([A-Za-z0-9_][A-Za-z0-9_.%-]*)(.*)$')
  end
  local port = tail and tail:match('^:([0-9]+)$')
  if not host or tail ~= '' and not port then
    error('expected ssh://[user@]host[:port]/path', 0)
  end
  return { user = user, host = host, port = port } --[[@as nvim.remotesync.Uri]]
end

--- @param uri nvim.remotesync.Uri
--- @param ssh_args string[]
--- @param remote_cmd string[]
--- @return string[]
local function ssh_cmd(uri, ssh_args, remote_cmd)
  -- "strict": a name can come from a file or a session, so an unknown host key is not accepted,
  -- unless ssh_config says so.
  -- "-S none": a shared connection would keep the forward, and outlive Nvim.
  local args = vim.list_extend({ '-S', 'none' }, ssh_args)
  return net_ssh._get_ssh_cmd(uri, { strict = true, ssh_args = args, remote_cmd = remote_cmd })
end

--- Says why `ssh`, or what it ran there, failed.
---
--- @param uri nvim.remotesync.Uri
--- @param stderr string
--- @return string? reason
local function failure(uri, stderr)
  if stderr:find('Host key verification failed') then
    local port = uri.port and ('-p %s '):format(uri.port) or ''
    local user = uri.user and uri.user .. '@' or ''
    return ('unknown or changed host key: run "ssh %s%s%s" once'):format(port, user, uri.host)
  end
  return vim.trim(stderr):match('[^\n]+$')
end

--- Starts the Nvim server of the user on the other machine, if it is not running.
---
--- @param uri nvim.remotesync.Uri
--- @return string sock Its socket, on that machine.
local function start_server(uri)
  local cmd = ssh_cmd(uri, {}, { 'sh', '-s' })
  local out = vim.system(cmd, { stdin = start_script, text = true }):wait(M._timeout)
  if out.code == 124 then
    error(('no answer within %s seconds'):format(M._timeout / 1000), 0)
  end
  -- It goes into an argument of `ssh`, where ":" separates the two ends and "%" is expanded.
  local sock = ('\n' .. out.stdout):match('\nNVIM_SOCK=(/[A-Za-z0-9_./+%-]+)\n')
  if not sock then
    error(failure(uri, assert(out.stderr)) or ('ssh failed with code %d'):format(out.code), 0)
  end
  return sock
end

--- Forwards a new local socket to `remote_sock`.
---
--- @param uri nvim.remotesync.Uri
--- @param remote_sock string
--- @return nvim.remotesync.Tunnel
local function open_tunnel(uri, remote_sock)
  local sock = vim.fn.tempname()
  -- The forward lasts as long as this command, which ends when its stdin does, also if Nvim is
  -- killed.
  local cmd = ssh_cmd(uri, { '-L', sock .. ':' .. remote_sock }, { 'echo ready; exec cat' })
  local ready, exit = false, nil --- @type boolean, vim.SystemCompleted?
  local proc = vim.system(cmd, {
    stdin = true,
    text = true,
    stdout = function(_, data)
      ready = ready or (data or ''):find('ready') ~= nil
    end,
  }, function(out)
    exit = out
  end)
  local _, wait_error = vim.wait(M._timeout, function()
    return ready or exit ~= nil
  end, 10)
  -- The server answered there just now. If it does not here, the forward is what fails.
  if not (ready and net_ssh._answers(sock)) then
    proc:kill('sigterm')
    local reason = wait_error == -2 and 'interrupted'
      or exit and failure(uri, assert(exit.stderr))
      or ready and 'is socket forwarding allowed there? (AllowStreamLocalForwarding)'
      or ('no answer within %s seconds'):format(M._timeout / 1000)
    error('cannot forward a socket: ' .. reason, 0)
  end
  return { proc = proc, sock = sock }
end

--- @param addr string
--- @return string? sock Of the tunnel to `addr`, if there is one. Does not connect.
function M.sock_of(addr)
  return tunnels[addr] and tunnels[addr].sock
end

--- Gets a local socket which leads to the Nvim of `addr`. Reuses the tunnel while it lasts, else
--- blocks until there is a new one. Raises an error if that fails.
---
--- @param addr string "ssh://[user@]host[:port]"
--- @return string sock
function M.get_sock(addr)
  if vim.fn.has('win32') == 1 then
    error('ssh:// is not supported on Windows', 0)
  end
  local tunnel = tunnels[addr]
  if tunnel then
    -- The server there can have exited while the tunnel lasted. Then it is started again.
    if not tunnel.proc:is_closing() and net_ssh._answers(tunnel.sock) then
      return tunnel.sock
    end
    tunnel.proc:kill('sigterm')
    tunnels[addr] = nil
  end
  local uri = parse_addr(addr)
  tunnel = open_tunnel(uri, start_server(uri))
  tunnels[addr] = tunnel
  return tunnel.sock
end

local group = api.nvim_create_augroup('nvim.remotesync.ssh')

-- Not |VimLeavePre|: another autocommand for that can still save a file.
nvim_on('VimLeave', group, function()
  for _, tunnel in pairs(tunnels) do
    tunnel.proc:kill('sigterm')
  end
end)

-- The other machine.

--- Quits this server once it had no client for `limit` milliseconds, unless text is unsaved.
---
--- @param limit integer?
function M._reap(limit)
  limit = limit or idle_limit
  local interval = math.min(limit, 60000)
  local idle = 0
  local timer = assert(vim.uv.new_timer())
  timer:start(
    interval,
    interval,
    vim.schedule_wrap(function()
      local has_client = vim.iter(api.nvim_list_chans()):any(function(chan)
        return chan.mode == 'rpc' and chan.stream == 'socket'
      end)
      idle = has_client and 0 or idle + interval
      if idle >= limit then
        -- Nvim itself refuses with unsaved text or a running terminal. Nobody is there to ask.
        vim.o.confirm = false
        pcall(vim.cmd.qall)
      end
    end)
  )
  nvim_on('VimLeavePre', group, function()
    timer:close()
  end)
end

--- Makes this Nvim the server, once its config is loaded: a file which is opened before that gets
--- no filetype, and so no language server.
---
--- @param sock string
function M._listen(sock)
  M._reap()
  nvim_on('VimEnter', group, function()
    if not pcall(vim.fn.serverstart, sock) then
      vim.cmd('qall!') -- Another server was faster.
    end
  end)
end

--- Starts the server of this user unless it runs, and prints its socket. The server has the user's
--- config, and outlives the SSH connection, with unsaved text and language servers.
function M._serve()
  local uid = vim.uv.getuid()
  local dir = vim.fs.joinpath(assert(vim.uv.os_tmpdir()), 'nvim-remotesync.' .. uid)
  vim.uv.fs_mkdir(dir, 448) -- 0700
  -- The directory may be in a shared /tmp, where another user could have made it first.
  local stat = vim.uv.fs_lstat(dir)
  if
    not stat
    or stat.type ~= 'directory'
    or stat.uid ~= uid
    or bit.band(stat.mode, 63) ~= 0 -- 0077
  then
    io.stderr:write(dir .. ' is not a private directory of yours\n')
    return
  end
  local sock = vim.fs.joinpath(dir, 'nvim.sock')
  -- Only the one who made this directory starts the server, the others wait for it.
  local lock = vim.fs.joinpath(dir, 'lock')
  local old = vim.uv.fs_stat(lock)
  if old and os.time() - old.mtime.sec > 60 then
    vim.uv.fs_rmdir(lock) -- Left by one which was killed.
  end
  local is_locked = false
  local ok = vim.wait(25000, function() -- Less than the time limit of the other side.
    if not is_locked and not net_ssh._answers(sock) and vim.uv.fs_mkdir(lock, 448) then
      is_locked = true
      -- Nvim itself replaces the socket of a killed server.
      local listen = ('+lua require("nvim.remotesync.ssh")._listen(%q)'):format(sock)
      vim.fn.jobstart(
        { vim.v.progpath, '--headless', listen },
        { detach = true, stdin = 'null', cwd = vim.uv.os_homedir() }
      )
    end
    return net_ssh._answers(sock)
  end, 20)
  if is_locked and ok then -- Else it may still load its config: do not start another one now.
    vim.uv.fs_rmdir(lock)
  end
  if ok then
    io.stdout:write(('NVIM_SOCK=%s\n'):format(sock))
  else
    io.stderr:write('Nvim there did not start to listen (does its config ask a question?)\n')
  end
end

return M
