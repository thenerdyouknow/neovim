-- Tests for connecting by itself with ssh:// names. The "other machine" is this one, behind a fake
-- ssh.

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, matches, retry = t.eq, t.matches, t.retry

describe('remotesync over ssh', function()
  if t.skip(t.is_os('win'), 'N/A: the "other machine" needs a POSIX shell') then
    return
  end

  local dir --- @type string The other machine: short, for the socket paths.

  --- @return string
  local function remote_file(name)
    return ('%s/home/%s'):format(dir, name)
  end

  --- @return string
  local function ssh_log()
    return t.read_file(dir .. '/log') or ''
  end

  local function tunnel_count()
    local _, count = ssh_log():gsub('%-L [^\n]*echo ready', '')
    return count
  end

  --- @return string[]
  local function lines()
    return n.api.nvim_buf_get_lines(0, 0, -1, true)
  end

  --- @return string[] args Which make the local Nvim use the fake ssh.
  local function fake_ssh()
    local fake = vim.fs.abspath('test/functional/fixtures/remotesync-fake-ssh.lua')
    local cmd = { vim.fs.abspath(n.nvim_prog), '-l', fake, dir }
    local lua = vim.inspect(cmd, { newline = ' ', indent = '' })
    return { '--cmd', 'lua require("vim.net._ssh").ssh_cmd = ' .. lua }
  end

  --- @return integer chan To the server on the other machine.
  local function server_chan()
    local sock = vim.fn.glob(dir .. '/nvim-remotesync.*/nvim.sock', true, true)[1]
    return vim.fn.sockconnect('pipe', sock, { rpc = true })
  end

  local function stop_server()
    local ok, chan = pcall(server_chan)
    if ok then
      pcall(vim.rpcrequest, chan, 'nvim_command', 'qall!')
      pcall(vim.fn.chanclose, chan)
    end
  end

  before_each(function()
    dir = assert(vim.uv.fs_realpath(assert(vim.uv.fs_mkdtemp('/tmp/rsXXXXXX'))))
    n.mkdir_p(remote_file('bin'))
    n.mkdir_p(remote_file('proj'))
    -- Only a login shell finds Nvim.
    t.write_file(remote_file('.profile'), 'export PATH="$HOME/bin:$PATH"\n')
    local nvim = ('#!/bin/sh\nVIMRUNTIME="%s" exec "%s" "$@"\n'):format(
      vim.fs.abspath('runtime'),
      vim.fs.abspath(n.nvim_prog)
    )
    t.write_file(remote_file('bin/nvim'), nvim)
    assert(vim.uv.fs_chmod(remote_file('bin/nvim'), tonumber('755', 8)))
    t.write_file(remote_file('proj/a.lua'), 'local a\n')
    t.write_file(remote_file('proj/b.txt'), 'bee\n')

    n.clear({ args = fake_ssh() })
    n.command('runtime! plugin/remotesync.lua plugin/dir.lua')
    n.command('filetype plugin on')
  end)

  after_each(function()
    n.expect_exit(n.command, 'qall!')
    -- The local Nvim leaves no tunnel behind.
    local pid = tonumber(t.read_file(dir .. '/pid'))
    if pid then
      retry(nil, nil, function()
        eq(nil, (vim.uv.kill(pid, 0)) == 0 or nil)
      end)
    end
    stop_server()
    n.rmdir(dir)
  end)

  it('opens a file in the home directory, edits and writes it', function()
    n.command('edit ssh://me@box/~/proj/a.lua')
    eq({ 'local a' }, lines())
    eq('lua', n.eval('&filetype'))
    n.feed('A = 1<Esc>')
    n.command('write')
    eq('local a = 1\n', t.read_file(remote_file('proj/a.lua')))
    eq(0, n.eval('&modified'))
    eq(nil, ssh_log():find('a.lua', 1, true))
    eq(nil, ssh_log():find('accept-new', 1, true))
    matches('%-S none %-L ', ssh_log())
    n.command('edit ssh://me@box:2222/~/proj/b.txt')
    matches('%-p 2222 %-%- me@box', ssh_log())
  end)

  it('opens a file which is named when Nvim starts', function()
    local args = fake_ssh()
    table.insert(args, 'ssh://box/~/proj/b.txt')
    n.clear({ args_rm = { '-u' }, args = args })
    -- Requests are answered while it connects.
    retry(nil, nil, function()
      eq({ 'bee' }, lines())
    end)
  end)

  it('lists a directory, and has one buffer for a file, over one tunnel', function()
    n.command('edit ssh://box/~/proj/')
    retry(nil, nil, function()
      eq({ 'a.lua', 'b.txt' }, lines())
    end)
    n.feed('j<CR>')
    retry(nil, nil, function()
      eq({ 'bee' }, lines())
    end)
    local buf = n.api.nvim_get_current_buf()
    n.feed('-')
    retry(nil, nil, function()
      eq('ssh://box/~/proj/', n.api.nvim_buf_get_name(0))
    end)
    n.command('edit ssh://box/~/proj/b.txt')
    eq(buf, n.api.nvim_get_current_buf())
    eq(1, tunnel_count())
  end)

  it('takes a name without a path as the home directory', function()
    n.command('edit ssh://box')
    retry(nil, nil, function()
      eq(true, vim.list_contains(lines(), 'proj/'))
    end)
    n.fn.search('^proj/')
    n.feed('<CR>')
    retry(nil, nil, function()
      eq('ssh://box/~/proj/', n.api.nvim_buf_get_name(0))
    end)
  end)

  it('opens an entry of the root directory', function()
    n.command('edit ssh://box/')
    retry(nil, nil, function()
      eq(true, vim.list_contains(lines(), 'usr/'))
    end)
    n.fn.search('^usr/')
    n.feed('<CR>')
    retry(nil, nil, function()
      eq('ssh://box/usr/', n.api.nvim_buf_get_name(0))
    end)
  end)

  it('gives open() the absolute path', function()
    local name = n.exec_lua(function()
      require('nvim.remotesync').open('ssh://box', '~/proj/b.txt')
      return vim.api.nvim_buf_get_name(0)
    end)
    eq('ssh://box' .. remote_file('proj/b.txt'), name)
  end)

  it('shows the diagnostics of the other machine', function()
    n.command('edit ssh://box/~/proj/b.txt')
    local chan = server_chan()
    local code = [[
      local d = { lnum = 0, col = 0, message = 'from there' }
      vim.diagnostic.set(vim.api.nvim_create_namespace('x'), vim.fn.bufnr('b.txt'), { d })
    ]]
    vim.rpcrequest(chan, 'nvim_exec_lua', code, {})
    vim.fn.chanclose(chan)
    retry(nil, nil, function()
      eq('from there', n.exec_lua('return (vim.diagnostic.get(0)[1] or {}).message'))
    end)
  end)

  it('jumps to a definition with the name which a file in the home directory has', function()
    n.command('edit ssh://box/~/proj/b.txt')
    local chan = server_chan()
    -- A server which finds each definition in a.lua.
    local code = [[
      local buf = vim.fn.bufnr('b.txt')
      local uri = vim.uri_from_bufnr(buf):gsub('b.txt', 'a.lua')
      local pos = { line = 0, character = 6 }
      _G.answers = {
        initialize = { capabilities = { definitionProvider = true } },
        ['textDocument/definition'] = { uri = uri, range = { start = pos, ['end'] = pos } },
      }
      local function cmd()
        return {
          request = function(method, _, callback)
            callback(nil, _G.answers[method])
            return true, 1
          end,
          notify = function() end,
          is_closing = function() end,
          terminate = function() end,
        }
      end
      vim.lsp.start({ name = 'fake', cmd = cmd }, { bufnr = buf })
    ]]
    vim.rpcrequest(chan, 'nvim_exec_lua', code, {})
    retry(nil, nil, function()
      eq(1, n.exec_lua('return #vim.lsp.get_clients({ bufnr = 0 })'))
    end)
    -- As a path this is "a:22/x", which would continue the name of the host.
    local evil = '_G.answers["textDocument/definition"].uri = ...'
    vim.rpcrequest(chan, 'nvim_exec_lua', 'uri = _G.answers["textDocument/definition"].uri', {})
    vim.rpcrequest(chan, 'nvim_exec_lua', evil, { 'file:///a:22/x' })
    local request = [[
      local params = vim.lsp.util.make_position_params(0, 'utf-16')
      return vim.lsp.buf_request_sync(0, 'textDocument/definition', params, 10000)
    ]]
    local _, answer = next(n.exec_lua(request))
    eq(0, #answer.result)
    vim.rpcrequest(chan, 'nvim_exec_lua', '_G.answers["textDocument/definition"].uri = uri', {})
    vim.fn.chanclose(chan)
    n.exec_lua('vim.lsp.buf.definition()')
    retry(nil, nil, function()
      eq('ssh://box/~/proj/a.lua', n.api.nvim_buf_get_name(0))
      eq({ 'local a' }, lines())
    end)
  end)

  it('connects again on :write after the tunnel is killed, and only then', function()
    n.command('edit ssh://box/~/proj/b.txt')
    n.feed('ccfirst<Esc>')
    eq(0, vim.uv.kill(assert(tonumber(t.read_file(dir .. '/pid'))), 'sigkill'))
    retry(nil, nil, function()
      eq(
        0,
        n.exec_lua(function()
          return #vim.tbl_filter(function(c)
            return c.stream == 'socket' and c.client ~= nil
          end, vim.api.nvim_list_chans())
        end)
      )
    end)
    n.command('doautocmd BufEnter')
    n.feed('Osecond<Esc>')
    eq(1, tunnel_count())
    n.command('write')
    eq('second\nfirst\n', t.read_file(remote_file('proj/b.txt')))
    eq(2, tunnel_count())
  end)

  it('writes to the home directory after the server there was restarted', function()
    n.command('edit ssh://box/~/proj/b.txt')
    stop_server()
    n.feed('ccnew<Esc>')
    retry(nil, nil, function()
      n.command('silent! write!')
      eq('new\n', t.read_file(remote_file('proj/b.txt')))
    end)
  end)

  it('says what failed, without waiting for a key', function()
    local function err(host)
      return t.pcall_err(n.command, ('edit ssh://%s/~/x'):format(host))
    end
    matches('Could not resolve hostname', err('nohost'))
    matches('Permission denied %(publickey%)', err('nokey'))
    matches('unknown or changed host key: run "ssh me@stranger" once', err('me@stranger'))
    matches('cannot forward a socket: .*AllowStreamLocalForwarding', err('noforward'))

    local private = ('%s/nvim-remotesync.%s'):format(dir, vim.uv.getuid())
    assert(vim.uv.fs_chmod(private, tonumber('755', 8)))
    matches('is not a private directory of yours', err('box'))
    assert(vim.uv.fs_chmod(private, tonumber('700', 8)))

    n.mkdir_p(remote_file('none'))
    assert(vim.uv.fs_symlink('/usr/bin/env', remote_file('none/env')))
    t.write_file(remote_file('.profile'), 'export PATH="$HOME/none"\n')
    matches('no "nvim" in the %$PATH of a login shell there', err('box'))

    local screen = Screen.new(60, 8)
    n.feed(':edit ssh://nokey/~/y<CR>')
    screen:expect({ any = 'Permission denied' })
    eq({ mode = 'n', blocking = false }, n.api.nvim_get_mode())
  end)

  it('says that the time limit passed', function()
    n.exec_lua("require('nvim.remotesync.ssh')._timeout = 1")
    matches('no answer within', t.pcall_err(n.command, 'edit ssh://box/~/x'))
  end)

  it('uses a build of Nvim there which is not installed', function()
    n.mkdir_p(remote_file('src/build/bin'))
    assert(vim.uv.fs_copyfile(n.nvim_prog, remote_file('src/build/bin/nvim')))
    assert(vim.uv.fs_symlink(vim.fs.abspath('runtime'), remote_file('src/runtime')))
    assert(vim.uv.fs_unlink(remote_file('bin/nvim')))
    assert(vim.uv.fs_symlink('../src/build/bin/nvim', remote_file('bin/nvim')))
    n.command('edit ssh://box/~/proj/b.txt')
    eq({ 'bee' }, lines())
    local chan = server_chan()
    eq(remote_file('src/runtime'), vim.rpcrequest(chan, 'nvim_eval', '$VIMRUNTIME'))
    vim.fn.chanclose(chan)
  end)

  it('waits for the config there, which can handle requests while it loads', function()
    n.mkdir_p(remote_file('.config/nvim'))
    t.write_file(remote_file('.config/nvim/init.lua'), 'vim.wait(500)\n')
    n.command('edit ssh://box/~/proj/a.lua')
    local chan = server_chan()
    eq('lua', vim.rpcrequest(chan, 'nvim_eval', 'getbufvar("a.lua", "&filetype")'))
    vim.fn.chanclose(chan)
  end)

  it('says that the Nvim there is too old', function()
    local wrapper = t.read_file(remote_file('bin/nvim'))
    local old = [[--cmd "lua package.preload['nvim.remotesync.ssh'] = error"]]
    t.write_file(remote_file('bin/nvim'), (wrapper:gsub('"%$@"', function()
      return old .. ' "$@"'
    end)))
    matches('no remotesync module', t.pcall_err(n.command, 'edit ssh://box/~/x'))
  end)

  it('saves when an autocommand writes the file while leaving', function()
    n.command('edit ssh://box/~/proj/b.txt')
    n.command('autocmd VimLeavePre * ++nested write')
    n.feed('ccleaving<Esc>')
    n.expect_exit(n.command, 'qall!')
    eq('leaving\n', t.read_file(remote_file('proj/b.txt')))
    n.clear()
  end)

  it('refuses an address which could be an option or shell code', function()
    for _, host in ipairs({ '-oProxyCommand=x', 'a;b', '$(x)', 'me@-x', 'a:b', 'a%20b', '[-x]' }) do
      local name = n.fn.fnameescape('ssh://' .. host .. '/x')
      matches('expected ssh://', t.pcall_err(n.command, 'edit ' .. name))
    end
    eq('', ssh_log())
  end)

  it('refuses a path of the other machine which would change the host', function()
    n.command('edit ssh://box/~/proj/b.txt')
    local chan = server_chan()
    vim.rpcrequest(
      chan,
      'nvim_exec_lua',
      [[
        require('nvim.remotesync')._remote_open = function(path)
          return path == 'dir' and { path = '.evil/x/' }
            or { id = 'x', path = '@evil/x', text = '', modified = false }
        end
      ]],
      {}
    )
    vim.fn.chanclose(chan)
    for _, path in ipairs({ 'dir', 'file' }) do
      matches(
        'not a valid path',
        t.pcall_err(n.exec_lua, 'require("nvim.remotesync").open("ssh://box", ...)', path)
      )
    end
    eq({ 'bee' }, lines())
    eq(nil, ssh_log():find('evil', 1, true))
  end)

  it('starts one server for two first connections at once', function()
    local function serve()
      return vim.system({
        n.nvim_prog,
        '--clean',
        '--headless',
        '+lua require("nvim.remotesync.ssh")._serve()',
        '+qa!',
      }, { env = { TMPDIR = dir, VIMRUNTIME = vim.fs.abspath('runtime') } })
    end
    -- Also with the lock of one which was killed while it started the server.
    local private = ('%s/nvim-remotesync.%s'):format(dir, vim.uv.getuid())
    assert(vim.uv.fs_mkdir(private, tonumber('700', 8)))
    assert(vim.uv.fs_mkdir(private .. '/lock', tonumber('700', 8)))
    assert(vim.uv.fs_utime(private .. '/lock', 0, 0))
    local first, second = serve(), serve()
    matches('NVIM_SOCK=', first:wait().stdout)
    matches('NVIM_SOCK=', second:wait().stdout)
    local servers = vim.system({ 'pgrep', '-f', '--', '_listen.*' .. dir }):wait().stdout
    matches('^%d+\n$', servers) -- One process.
  end)

  it('has a server there which quits without a client, but not with unsaved text', function()
    n.command('edit ssh://box/~/proj/b.txt')
    local chan = server_chan()
    local function is_modified()
      return vim.rpcrequest(chan, 'nvim_eval', 'getbufvar("b.txt", "&modified")')
    end
    vim.rpcrequest(chan, 'nvim_exec_lua', "require('nvim.remotesync.ssh')._reap(10)", {})
    n.feed('ccunsaved<Esc>')
    retry(nil, nil, function()
      eq(1, is_modified())
    end)
    vim.fn.chanclose(chan)
    n.command('bwipeout!')
    -- A negative can only be waited for: many intervals of the timer pass without a client.
    vim.uv.sleep(200)
    chan = server_chan()
    eq(1, is_modified())
    local sock = vim.fn.glob(dir .. '/nvim-remotesync.*/nvim.sock', true, true)[1]
    vim.rpcrequest(chan, 'nvim_command', 'bwipeout! b.txt')
    vim.fn.chanclose(chan)
    retry(nil, nil, function()
      eq(nil, (vim.uv.fs_stat(sock)))
    end)
  end)
end)
