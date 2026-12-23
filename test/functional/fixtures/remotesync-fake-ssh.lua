-- Fake `ssh` for the remotesync tests: nvim -l remotesync-fake-ssh.lua {dir} {ssh-args}
--
-- The "other machine" is this one, with HOME={dir}/home and TMPDIR={dir}. Unlike a real ssh it has
-- no shared master connection, so a forward lasts exactly as long as this process. It relays the
-- bytes itself: killing it cuts the connections, as a lost link does.
--
-- {dir}/pid gets the PID of the latest tunnel, {dir}/log one line of args per run.
-- {dir}/delay: milliseconds which each message takes through the tunnel, in each direction.
-- The hosts "nohost", "nokey" and "stranger" fail as ssh does. "noforward" refuses to forward.

io.stdout:setvbuf('no')
local dir = table.remove(_G.arg, 1) --- @type string

local function append(name, text, mode)
  local f = assert(io.open(vim.fs.joinpath(dir, name), mode or 'a'))
  f:write(text)
  f:close()
end
append('log', table.concat(_G.arg, ' ') .. '\n')

local opts = {} --- @type table<string, string|true>
local i = 1
while _G.arg[i] ~= '--' do
  local flag = assert(_G.arg[i]:match('^%-(%a)$'), 'unexpected arg ' .. _G.arg[i])
  if flag == 'G' or flag == 'T' then
    opts[flag], i = true, i + 1
  else
    if flag ~= 'o' then
      opts[flag] = _G.arg[i + 1]
    end
    i = i + 2
  end
end
local host = assert(_G.arg[i + 1]):gsub('^.*@', '')
local cmd = table.concat(_G.arg, ' ', i + 2)

if opts.G then
  io.stdout:write('stricthostkeychecking ask\nserveraliveinterval 0\n')
  os.exit(0)
elseif host == 'nohost' then
  io.stderr:write('ssh: Could not resolve hostname nohost: nodename nor servname provided\n')
  os.exit(255)
elseif host == 'nokey' then
  io.stderr:write('me@nokey: Permission denied (publickey).\n')
  os.exit(255)
elseif host == 'stranger' and not table.concat(_G.arg, ' '):find('accept-new', 1, true) then
  io.stderr:write('No ED25519 host key is known for stranger.\nHost key verification failed.\n')
  os.exit(255)
end

--- Passes on what `from` receives to `to`, after `delay` ms, and closes both at the end.
local function relay(from, to, delay)
  from:read_start(function(_, data)
    local timer = assert(vim.uv.new_timer())
    timer:start(delay, 0, function()
      timer:close()
      if data then
        if not to:is_closing() then
          to:write(data)
        end
      else
        for _, pipe in ipairs({ from, to }) do
          if not pipe:is_closing() then
            pipe:close()
          end
        end
      end
    end)
  end)
end

if opts.L then
  local sock, remote_sock = opts.L:match('^([^:]+):([^:]+)$')
  local file = io.open(vim.fs.joinpath(dir, 'delay'))
  local delay = file and tonumber(file:read('*a')) or 0
  local listener = assert(vim.uv.new_pipe())
  assert(listener:bind(sock))
  assert(listener:listen(16, function()
    local near, far = assert(vim.uv.new_pipe()), assert(vim.uv.new_pipe())
    listener:accept(near)
    if host == 'noforward' then
      near:close()
      return
    end
    far:connect(remote_sock, function(err)
      if err then
        near:close()
        return
      end
      relay(near, far, delay)
      relay(far, near, delay)
    end)
  end))
  append('pid', tostring(vim.uv.os_getpid()), 'w')
end

-- As sshd: the command runs in the login shell (here `sh`), with the environment of that machine.
local exit_code --- @type integer?
assert(vim.uv.spawn('/bin/sh', {
  args = { '-c', cmd },
  stdio = { 0, 1, 2 },
  env = {
    'HOME=' .. dir .. '/home',
    'TMPDIR=' .. dir,
    'SHELL=/bin/sh',
    'PATH=/usr/bin:/bin',
  },
}, function(code)
  exit_code = code
end))
vim.wait(vim._maxint, function()
  return exit_code ~= nil
end, 10)
os.exit(exit_code)
