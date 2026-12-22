-- Tests for connecting again after a lost connection, and for reading a remote file again.

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local exec_lua_in = require('test.functional.testnvim.exec_lua')
local remotesync = require('test.functional.plugin.remotesync.testutil')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, matches, retry = t.eq, t.matches, t.retry
local api, command, feed = n.api, n.command, n.feed
local new_file, on_remote, open = remotesync.new_file, remotesync.on_remote, remotesync.open
local on_remote_buf, remote_lines = remotesync.on_remote_buf, remotesync.remote_lines
local socket_chans, flush = remotesync.socket_chans, remotesync.flush
local cut, freeze, thaw = remotesync.cut, remotesync.freeze, remotesync.thaw

describe('remotesync', function()
  local remote --- @type test.Session
  local addr --- @type string

  before_each(function()
    remote, addr = remotesync.start()
  end)

  after_each(function()
    remote:close()
  end)

  local function restart()
    remote = remotesync.restart()
    retry(nil, nil, function()
      eq({}, socket_chans())
    end)
  end

  --- Creates a remote file with the line "one" and opens it in the local Nvim.
  ---
  --- @return string path
  --- @return integer buf
  local function open_one()
    local path = new_file('one\n')
    return path, open(path)
  end

  local function read(path)
    return (t.read_file(path))
  end

  local function is_modified()
    return api.nvim_get_option_value('modified', {})
  end

  --- @param path string
  --- @param addr_ string?
  local function name_of(path, addr_)
    return ('remotesync://%s/%s'):format(
      n.exec_lua('return vim.uri.encode(..., "rfc2396")', addr_ or addr),
      path
    )
  end

  --- Runs a command which must fail, and returns its error.
  local function fails(cmd)
    local ok, err = n.exec_lua(function(c)
      return pcall(vim.cmd, c)
    end, cmd)
    eq(false, ok)
    return err
  end

  --- Checks that the text is saved, and that later edits are sent and saved.
  ---
  --- @param path string
  local function expect_working(path)
    eq(false, is_modified())
    eq(table.concat(n.buf_lines(0), '\n') .. '\n', read(path))
    eq(n.buf_lines(0), remote_lines(path))
    feed('ggA+<Esc>')
    flush()
    eq(n.buf_lines(0), remote_lines(path))
    command('write')
    eq(table.concat(n.buf_lines(0), '\n') .. '\n', read(path))
    eq(1, #socket_chans())
  end

  --- Runs `cmd`, which reads the file, and returns the messages which it shows.
  local function run(cmd)
    command('messages clear')
    n.exec_lua(function(c)
      pcall(vim.cmd, c)
    end, cmd)
    return n.exec_capture('messages')
  end

  describe(':write after the connection was lost', function()
    it('connects again and saves everything which was typed', function()
      local path = open_one()
      feed('A before<Esc>')
      flush()
      cut()
      feed('A during<CR>the break<Esc>')
      retry(nil, nil, function()
        eq('remotesync: edits are no longer sent to the remote', n.exec_capture('messages'))
      end)
      feed('A.<Esc>')
      eq('remotesync: edits are no longer sent to the remote', n.exec_capture('messages'))
      eq(true, is_modified())
      matches('E37', t.pcall_err(command, 'quit'))
      command('write')
      eq({ 'one before during', 'the break.' }, n.buf_lines(0))
      expect_working(path)
    end)

    for name, change in pairs({
      ['the remote text'] = function(path)
        on_remote_buf(path, 'call setline(1, "other")')
      end,
      ['the file'] = function(path)
        t.write_file(path, 'other\n', true)
      end,
    }) do
      it(('needs "!" if something else changed %s meanwhile'):format(name), function()
        local path = open_one()
        cut()
        feed('ccmine<Esc>')
        change(path)
        local text, lines = read(path), remote_lines(path)
        matches('something else changed it on the remote', fails('write'))
        eq({ text, lines }, { read(path), remote_lines(path) })
        eq(true, is_modified())
        command('write!')
        expect_working(path)
      end)
    end

    it('drops edits which the old connection delivers late', function()
      local path = open_one()
      n.exec_lua(function()
        local notify = vim.rpcnotify
        vim.rpcnotify = function(chan, method, code, args)
          _G.sent = _G.sent or { code, args }
          return notify(chan, method, code, args)
        end
      end)
      feed('A two<Esc>')
      flush()
      feed('A more<Esc>')
      flush()
      cut()
      command('write')
      remote:request('nvim_exec_lua', unpack(n.exec_lua('return _G.sent')))
      eq({ 'one two more' }, remote_lines(path))
      feed('A three<Esc>')
      flush()
      eq({ 'one two more three' }, remote_lines(path))
    end)

    it('is not disturbed by a read which the old connection delivers late', function()
      local path = open_one()
      n.exec_lua(function()
        local request = vim.rpcrequest
        vim.rpcrequest = function(_, _, _, code, args)
          vim.rpcrequest = request
          _G.held = { code, args }
          error('timed out', 0)
        end
      end)
      matches('cannot open', run('edit'))
      cut()
      command('write')
      feed('A two<Esc>')
      flush()
      remote:request('nvim_exec_lua', unpack(n.exec_lua('return _G.held')))
      feed('A three<Esc>')
      flush()
      eq({ 'one two three' }, remote_lines(path))
    end)

    it('that cannot connect leaves the buffer modified, also after undo', function()
      local path = open_one()
      feed('A two<Esc>')
      flush()
      on_remote(function()
        vim.fn.serverstop(vim.v.servername)
      end)
      cut()
      matches('connection failed', fails('write'))
      feed('u')
      eq({ 'one' }, n.buf_lines(0))
      eq(true, is_modified())
      eq('one\n', read(path))
    end)

    it('is not undone by a save which the old connection delivers late', function()
      local path = open_one()
      n.exec_lua(function()
        local request = vim.rpcrequest
        vim.rpcrequest = function(chan, opts, method, code, args)
          _G.save = _G.save or { code, args }
          return request(chan, opts, method, code, args)
        end
      end)
      feed('A old<Esc>')
      command('write')
      cut()
      feed('A new<Esc>')
      command('write')
      local _, result = remote:request('nvim_exec_lua', unpack(n.exec_lua('return _G.save')))
      eq('this connection was replaced', result.err)
      eq('one old new\n', read(path))
    end)

    it('needs "!" if the remote was restarted, and never writes another file', function()
      local path = open_one()
      local other_path = new_file('other\n')
      restart()
      local other = n.new_session(true)
      exec_lua_in(other, 2, function(a, p)
        require('nvim.remotesync').open(a, p)
      end, addr, other_path)
      feed('ccmine<Esc>')
      matches('the remote no longer knows this buffer %(use :w! to overwrite%)', fails('write'))
      eq({ 'one\n', 'other\n' }, { read(path), read(other_path) })
      command('write!')
      eq({ 'mine\n', 'other\n' }, { read(path), read(other_path) })
      eq({ 'other' }, remote_lines(other_path))
      expect_working(path)
      other:close()
    end)

    it('fails with a reason while the remote is gone, and works once it is back', function()
      local path = open_one()
      remote:request('nvim_command', 'set hidden')
      cut()
      feed('A two<Esc>')
      on_remote(function()
        vim.fn.serverstop(vim.v.servername)
      end)
      for _, cmd in ipairs({ 'write', 'write!' }) do
        matches('cannot save .*: connection failed', fails(cmd))
        eq({ 'one two' }, n.buf_lines(0))
        eq(true, is_modified())
        eq({}, socket_chans())
      end
      eq('one\n', read(path))
      on_remote(function(a)
        vim.fn.serverstart(a)
      end, addr)
      command('write')
      expect_working(path)
    end)

    it('fails within the time limit if the remote does not answer', function()
      local path = open_one()
      cut()
      feed('A two<Esc>')
      freeze()
      n.exec_lua(function()
        require('nvim.remotesync')._timeout = 100
      end)
      matches('no answer, .*Request timed out after 100 ms', fails('write'))
      matches('no answer, .*Request timed out after 100 ms', fails('write'))
      eq({ 'one two' }, n.buf_lines(0))
      eq(true, is_modified())
      eq(1, #socket_chans())
      thaw()
      n.exec_lua(function()
        require('nvim.remotesync')._timeout = 10000
      end)
      -- The requests which timed out are still carried out.
      command('write!')
      expect_working(path)
    end)

    it('does not touch another buffer of the same remote', function()
      local path1, buf1 = open_one()
      local path2 = open_one()
      cut()
      feed('A second<Esc>')
      command('buffer ' .. buf1)
      feed('A first<Esc>')
      command('write')
      eq({ 'one first\n', 'one\n' }, { read(path1), read(path2) })
      eq({ 'one' }, remote_lines(path2))
      eq(1, #socket_chans())
      command('buffer #')
      eq(true, is_modified())
      command('write')
      eq('one second\n', read(path2))
      eq(2, #socket_chans())
    end)

    it('rejects API calls over the new connection', function()
      open_one()
      cut()
      command('write')
      local request = { socket_chans(remote)[1], 'nvim_command', 'let g:pwned = 1' }
      local _, err = remote:request('nvim_call_function', 'rpcrequest', request)
      matches('Rejected API call from untrusted peer', err[2])
      eq(0, n.fn.exists('g:pwned'))
    end)
  end)

  describe(':edit', function()
    for name, change in pairs({
      ['in its buffer'] = function(path)
        on_remote_buf(path, 'call setline(1, "new")')
      end,
      ['in the file'] = function(path)
        t.write_file(path, 'new\n', true)
      end,
    }) do
      it('shows what changed on the remote ' .. name, function()
        local path = open_one()
        change(path)
        command('edit')
        eq({ 'new' }, n.buf_lines(0))
        feed('A!<Esc>')
        command('write')
        expect_working(path)
      end)
    end

    it('with "!" drops the changes of the user, also on the remote', function()
      local path = open_one()
      feed('A mine<Esc>')
      flush()
      command('edit!')
      eq({ 'one' }, n.buf_lines(0))
      eq({ 'one' }, remote_lines(path))
      eq(false, is_modified())
      eq(1, #socket_chans())
      feed('A two<Esc>')
      flush()
      command('edit!')
      eq({ 'one' }, remote_lines(path))
      command('write')
      expect_working(path)
    end)

    --- Opens a file, types in it, and lets ":edit!" fail on the remote, which cannot read the file.
    ---
    --- @return string path
    local function fail_to_reload()
      local path = open_one()
      feed('A mine<Esc>')
      flush()
      os.remove(path)
      n.mkdir_p(path)
      matches('cannot open .*: not a readable file', run('edit!'))
      n.rmdir(path)
      t.write_file(path, 'one\n', true)
      return path
    end

    it('with "!" which fails on the remote keeps the text, which :write then saves', function()
      local path = fail_to_reload()
      eq({ 'one mine' }, n.buf_lines(0))
      command('write')
      expect_working(path)
    end)

    it('with "!" which fails on the remote leaves no dropped text for others', function()
      local path = fail_to_reload()
      command('bwipeout!')
      open(path)
      eq({ 'one' }, n.buf_lines(0))
      eq(false, is_modified())
    end)

    it('with "!" is not undone by an edit which arrives late', function()
      local path = open_one()
      n.exec_lua(function()
        vim.rpcnotify = function(_, _, code, args)
          _G.held = { code, args }
          return 1
        end
      end)
      feed('A mine<Esc>')
      eq({ 'one mine' }, n.buf_lines(0)) -- The edit is sent before the next request.
      command('edit!')
      remote:request('nvim_exec_lua', unpack(n.exec_lua('return _G.held')))
      eq({ 'one' }, remote_lines(path))
    end)

    it('with "!" drops what a failed save left on the remote', function()
      local path = open_one()
      on_remote_buf(path, 'autocmd BufWritePre * ++once throw "boom"')
      feed('A mine<Esc>')
      fails('write')
      command('edit!')
      eq({ 'one' }, n.buf_lines(0))
      eq({ 'one' }, remote_lines(path))
    end)

    it('with "!" drops what was typed after saving changes of somebody else', function()
      local path = new_file('one\n')
      on_remote(function(p)
        vim.cmd.edit(p)
        vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'other' })
      end, path)
      open(path)
      command('write')
      feed('A mine<Esc>')
      flush()
      command('edit!')
      eq({ 'other' }, n.buf_lines(0))
      expect_working(path)
    end)

    it('shows the file as unmodified after the user undid the changes', function()
      local path = open_one()
      feed('A two<Esc>')
      flush()
      feed('u')
      flush()
      command('edit')
      eq({ 'one' }, n.buf_lines(0))
      eq(false, is_modified())
      expect_working(path)
    end)

    it('with nothing to drop does not disturb another local Nvim', function()
      local path = open_one()
      local other = n.new_session(true)
      exec_lua_in(other, 2, function(a, p)
        require('nvim.remotesync').open(a, p)
      end, addr, path)
      command('edit!')
      exec_lua_in(other, 2, function()
        vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'other' })
        vim.cmd.write()
      end)
      eq('other\n', read(path))
      other:close()
    end)

    it('by an autocommand while the file is opened connects again', function()
      command('filetype on | autocmd FileType lua ++once ++nested edit')
      local path = new_file('one\n', '.lua')
      open(path)
      eq({ 'one' }, n.buf_lines(0))
      expect_working(path)
    end)

    it('with "!" keeps changes in a buffer which a failed :write! loaded anew', function()
      local path = open_one()
      for _ = 1, 5 do
        feed('A.<Esc>')
        flush()
      end
      command('write')
      local tick = remotesync.remote_tick(path)
      on_remote_buf(path, 'bwipeout!')
      remote:request('nvim_command', 'autocmd BufWritePre * ++once throw "boom"')
      feed('ccmine<Esc>')
      matches('boom', fails('write!'))
      -- Give the new buffer the 'changedtick' which the old one had: that alone must not make it
      -- count as unchanged.
      on_remote(function(p, old_tick)
        local buf = vim.fn.bufnr(p)
        assert(vim.b[buf].changedtick < old_tick)
        while vim.b[buf].changedtick < old_tick do
          vim.api.nvim_buf_set_lines(buf, 0, -1, true, { 'other' })
        end
      end, path, tick)
      command('edit!')
      eq({ 'other' }, n.buf_lines(0))
    end)

    for name, case in pairs({
      ['before the file was opened'] = { 'before', { 'other mine' } },
      ['after the edits of the user'] = { 'after', { 'other' } },
    }) do
      it('with "!" keeps changes which somebody else made ' .. name, function()
        local path = new_file('one\n')
        local change = function()
          on_remote_buf(path, 'call setline(1, "other")')
        end
        if case[1] == 'before' then
          on_remote(function(p)
            vim.cmd.edit(p)
          end, path)
          change()
        end
        open(path)
        feed('A mine<Esc>')
        flush()
        if case[1] == 'after' then
          change()
        end
        command('edit!')
        eq(case[2], n.buf_lines(0))
        eq(true, is_modified())
        eq('one\n', read(path))
      end)
    end

    it('keeps the cursor and detects the filetype, and undo does not empty the buffer', function()
      command('filetype on')
      local path = new_file('aaa\nbbb\n', '.lua')
      open(path)
      feed('jll')
      command('set nostartofline | setlocal filetype= | edit')
      eq({ 2, 2 }, api.nvim_win_get_cursor(0))
      eq('lua', api.nvim_get_option_value('filetype', {}))
      feed('u')
      eq({ 'aaa', 'bbb' }, n.buf_lines(0))
    end)

    for _, cmd in ipairs({ 'edit', 'edit!' }) do
      it(('keeps the text if :%s cannot read the file'):format(cmd), function()
        local path = open_one()
        if cmd == 'edit!' then
          feed('A two<Esc>')
          flush()
        end
        local lines = n.buf_lines(0)
        on_remote(function()
          vim.fn.serverstop(vim.v.servername)
        end)
        cut()
        matches('cannot open .* on .*: connection failed', run(cmd))
        eq(lines, n.buf_lines(0))
        eq(true, is_modified())
        matches('connection failed', fails('write'))
        eq('one\n', read(path))
        feed('u')
        eq(lines, n.buf_lines(0))
        on_remote(function(a)
          vim.fn.serverstart(a)
        end, addr)
        command('write')
        expect_working(path)
      end)
    end

    it('keeps the text if the remote does not answer in time', function()
      local path = open_one()
      feed('A two<Esc>')
      flush()
      freeze()
      n.exec_lua(function()
        require('nvim.remotesync')._timeout = 100
      end)
      matches('cannot open .*: Request timed out after 100 ms', run('edit!'))
      eq({ 'one two' }, n.buf_lines(0))
      eq(true, is_modified())
      retry(nil, nil, function()
        eq({}, socket_chans())
      end)
      thaw()
      eq('one\n', read(path))
    end)

    it('reads the file of a restarted remote', function()
      local path = open_one()
      restart()
      t.write_file(path, 'new\n', true)
      command('edit')
      eq({ 'new' }, n.buf_lines(0))
      expect_working(path)
    end)

    it('does nothing by :doautocmd, which empties no buffer', function()
      local path = open_one()
      feed('A two<Esc>')
      flush()
      command('doautocmd BufReadCmd')
      eq({ 'one two' }, n.buf_lines(0))
      eq(1, #socket_chans())
      command('write')
      expect_working(path)
    end)

    it('that runs no autocommand leaves a buffer which is not saved', function()
      local path = open_one()
      command('noautocmd edit!')
      eq({ '' }, n.buf_lines(0))
      matches('this buffer is not connected to the remote file', fails('write!'))
      eq('one\n', read(path))
    end)
  end)

  for _, leave in ipairs({ 'bdelete', 'bunload' }) do
    it('reads the file again with :b # after :' .. leave, function()
      command('edit Xfirst')
      local path = open_one()
      command(leave)
      retry(nil, nil, function()
        eq({}, socket_chans())
      end)
      t.write_file(path, 'new\n', true)
      command('buffer #')
      eq({ 'new' }, n.buf_lines(0))
      eq(name_of(path), api.nvim_buf_get_name(0))
      expect_working(path)
    end)
  end

  it('drops at :b # what :bdelete! left on the remote', function()
    command('edit Xfirst')
    local path = open_one()
    feed('A two<Esc>')
    flush()
    command('bdelete!')
    eq({ 'one two' }, remote_lines(path))
    command('buffer #')
    eq({ 'one' }, n.buf_lines(0))
    eq({ 'one' }, remote_lines(path))
    expect_working(path)
  end)

  it('keeps the filetype if :b # after :bdelete cannot read the file', function()
    command('filetype on | edit Xfirst')
    local path = new_file('one\n', '.lua')
    open(path)
    on_remote(function()
      vim.fn.serverstop(vim.v.servername)
    end)
    cut()
    command('bdelete')
    matches('cannot open .*: connection failed', run('buffer #'))
    eq({ 'one' }, n.buf_lines(0))
    eq(true, is_modified())
    eq('lua', api.nvim_get_option_value('filetype', {}))
  end)

  describe('after a buffer was renamed, :edit!', function()
    it('brings no text of the old name if reading fails', function()
      open_one()
      local name = name_of('/file', n.new_pipename())
      command('file ' .. n.fn.fnameescape(name))
      matches('cannot open .*: connection failed', run('edit!'))
      eq({ '' }, n.buf_lines(0))
      eq(false, is_modified())
    end)

    it('drops no changes of the old file on the remote', function()
      local path, other = open_one(), new_file('other\n')
      feed('A mine<Esc>')
      flush()
      command('file ' .. n.fn.fnameescape(name_of(other)))
      command('edit!')
      eq({ 'other' }, n.buf_lines(0))
      open(path)
      eq({ 'one mine' }, n.buf_lines(0))
    end)
  end)

  it('forgets what open() fetched if open() fails', function()
    local path = new_file('one\n')
    command('set nohidden | call setline(1, "mine")')
    matches('E37', t.pcall_err(open, path))
    t.write_file(path, 'new\n', true)
    command('set hidden | edit ' .. n.fn.fnameescape(name_of(path)))
    eq({ 'new' }, n.buf_lines(0))
    expect_working(path)
  end)

  describe('name typed by hand', function()
    before_each(function()
      n.exec_lua("require('nvim.remotesync')")
    end)

    it('opens the file', function()
      command('filetype on')
      local path = new_file('one\n', '.lua')
      command('edit ' .. n.fn.fnameescape(name_of(path)))
      eq({ 'one' }, n.buf_lines(0))
      eq('lua', api.nvim_get_option_value('filetype', {}))
      feed('A two<Esc>')
      command('write')
      expect_working(path)
    end)

    it('takes the absolute paths of Windows', function()
      for _, path in ipairs({ 'C:/file', 'c:\\file', '\\\\server\\file' }) do
        local name = 'remotesync://address/' .. path
        matches('connection failed', run('edit ' .. n.fn.fnameescape(name)))
      end
    end)

    it('writes with "!" through a link to a file whose buffer the remote wiped out', function()
      t.skip(t.is_os('win'), 'N/A: creating symbolic links needs privileges')
      local path, link = new_file('one\n'), t.tmpname(false)
      assert(vim.uv.fs_symlink(path, link))
      on_remote(function(p)
        vim.cmd.edit(p)
        vim.cmd.enew()
      end, path)
      command('edit ' .. n.fn.fnameescape(name_of(link)))
      on_remote_buf(path, 'bwipeout!')
      feed('ccmine<Esc>')
      command('write!')
      eq('mine\n', read(path))
    end)

    it('writes with "!" if the path became a link to a file open on the remote', function()
      t.skip(t.is_os('win'), 'N/A: creating symbolic links needs privileges')
      local path, other = open_one(), new_file('other\n')
      on_remote(function(p, o)
        vim.cmd.edit(o)
        vim.cmd.bwipeout(vim.fn.bufnr(p))
        os.remove(p)
        assert(vim.uv.fs_symlink(o, p))
      end, path, other)
      feed('ccmine<Esc>')
      matches('something else changed it on the remote', fails('write'))
      eq('other\n', read(other))
      command('write!')
      eq('mine\n', read(other))
      eq(false, is_modified())
    end)

    for what, name in pairs({
      ['without a path'] = 'remotesync://address',
      ['with an empty path'] = 'remotesync://address/',
      ['with a relative path'] = 'remotesync://address/file',
      ['with "~"'] = 'remotesync://address/~/file',
      ['without an address'] = 'remotesync:////file',
    }) do
      it('fails with a reason ' .. what, function()
        local message = run('edit ' .. name)
        matches('expected remotesync://<address>/<absolute path>', message)
        eq(false, is_modified()) -- There is nothing to lose, so `:quit` must work.
        matches('this buffer is not connected', fails('write'))
      end)
    end

    it('fails with a message of one line if the address has control characters', function()
      local message = run('edit ' .. n.fn.fnameescape('remotesync://%0D%0Ax//x'))
      matches('^cannot open /x on   x: connection failed[^\r\n]*$', message)
    end)

    it('fails with a reason if nothing listens there, and works once something does', function()
      local path = new_file('one\n')
      local other = n.new_pipename()
      local name = name_of(path, other)
      matches('cannot open .*: connection failed', run('edit ' .. n.fn.fnameescape(name)))
      eq({ '' }, n.buf_lines(0))
      eq(false, is_modified())
      matches('this buffer is not connected to the remote file', fails('write!'))
      eq('one\n', read(path))
      on_remote(function(a)
        vim.fn.serverstart(a)
      end, other)
      command('edit!')
      eq({ 'one' }, n.buf_lines(0))
      eq(false, is_modified())
      expect_working(path)
    end)
  end)
end)
