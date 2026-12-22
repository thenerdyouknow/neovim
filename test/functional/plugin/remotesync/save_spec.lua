-- Tests for :write in a buffer opened with require('nvim.remotesync').

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')
local exec_lua_in = require('test.functional.testnvim.exec_lua')
local remotesync = require('test.functional.plugin.remotesync.testutil')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, matches, retry = t.eq, t.matches, t.retry
local api, command, feed = n.api, n.command, n.feed
local new_file, on_remote, open = remotesync.new_file, remotesync.on_remote, remotesync.open
local on_remote_buf = remotesync.on_remote_buf
local remote_lines, socket_chans = remotesync.remote_lines, remotesync.socket_chans
local flush, freeze, thaw = remotesync.flush, remotesync.freeze, remotesync.thaw

describe('remotesync :write', function()
  local remote --- @type test.Session
  local addr --- @type string

  before_each(function()
    remote, addr = remotesync.start()
  end)

  after_each(function()
    remote:close()
  end)

  --- Creates a remote file with the line "one" and opens it in the local Nvim.
  ---
  --- @return string path
  --- @return integer buf
  local function open_one()
    local path = new_file('one\n')
    return path, open(path)
  end

  --- @param path string
  --- @return string? text Nil if the file is missing.
  local function read(path)
    return (t.read_file(path))
  end

  local function is_modified()
    return api.nvim_get_option_value('modified', {})
  end

  --- Changes the current local buffer and runs `cmd` before the change is sent.
  ---
  --- @param line string New first line.
  --- @param cmd string
  local function set_line_and(line, cmd)
    n.exec_lua(function(l, c)
      vim.api.nvim_buf_set_lines(0, 0, 1, true, { l })
      vim.cmd(c)
    end, line, cmd)
  end

  --- @param path string
  --- @param text string
  local function expect_saved(path, text)
    eq(false, is_modified()) -- First, as this waits until typed keys are handled.
    eq(text, read(path))
    eq(text, table.concat(n.buf_lines(0), '\n') .. '\n')
    eq(n.buf_lines(0), remote_lines(path))
  end

  --- Checks that `cmd` fails with an error which names the file and gives a reason, and that the
  --- local text stays and still counts as unsaved.
  ---
  --- @param cmd string
  --- @param pattern string Pattern for the whole reason.
  --- @param path string
  local function expect_refused(cmd, pattern, path)
    local lines = n.buf_lines(0)
    local ok, err = n.exec_lua(function(c)
      return pcall(vim.cmd, c)
    end, cmd)
    eq(false, ok)
    local prefix = ('cannot save %s: '):format(path)
    local first = err:find(prefix, 1, true)
    matches('^' .. pattern .. '$', first and err:sub(first + #prefix) or err)
    eq(lines, n.buf_lines(0))
    eq(true, is_modified())
  end

  local changed = 'something else changed it on the remote %(use :w! to overwrite%)'
  local not_saved = 'the remote buffer still has unsaved changes '
    .. '%(is a character not in its encoding%?%)'
  local closed = 'the remote buffer was closed or has another name'

  it('saves an edit made just before, and later edits are sent as usual', function()
    local path = open_one()
    set_line_and('two', 'write')
    expect_saved(path, 'two\n')
    feed('A more<Esc>')
    flush()
    eq({ 'two more' }, remote_lines(path))
    eq(true, is_modified())
    command('write')
    expect_saved(path, 'two more\n')
  end)

  it('shows the same message as for a local file', function()
    command('set columns=300') -- Room for the whole path.
    local copy = new_file('one\n')
    command('edit ' .. n.fn.fnameescape(copy))
    -- Extras such as "[unix]" on Windows are left out.
    local message = n.exec_capture('write'):gsub('^".*"', ''):gsub(' %[unix%]', '')
    eq(' 1L, 4B written', message)
    local path = open_one()
    eq(('"%s"%s'):format(path, message), n.exec_capture('write'))
    command('set shortmess+=W') -- Nvim then leaves out the word.
    eq(('"%s" 1L, 4B'):format(path), n.exec_capture('write'))
  end)

  it('shows the numbers of the saved file', function()
    command('set columns=300')
    local path = new_file('')
    open(path)
    eq(('"%s" 0L, 0B written'):format(path), n.exec_capture('write'))
    on_remote_buf(path, 'autocmd BufWritePre * call setline(1, ["é", "b"])')
    eq(('"%s" 2L, 5B written'):format(path), n.exec_capture('write'))
  end)

  it('shows the end of a message which is too long, and never waits for a key', function()
    local screen = Screen.new(20, 5)
    command('set shortmess=')
    local path = open_one()
    feed(':write<CR>')
    screen:expect({ any = '<.*1L, 4B written' })
    local last_line = n.fn.join(n.fn.map(n.fn.range(1, 20), 'screenstring(&lines, v:val)'), '')
    local message = ('"%s" 1L, 4B written'):format(path)
    eq(('<%s '):format(message:sub(-#last_line + 2)), last_line)
    eq('n', api.nvim_get_mode().mode) -- It is "r" while waiting for <Enter>.
    eq('', n.exec_capture('messages')) -- As for a local file.
    command('call setline(1, "日本")')
    open_one()
    command('call setline(1, "second")')
    feed(':wall<CR>')
    screen:expect({ any = '<.*1L, 7B written' })
    eq('n', api.nvim_get_mode().mode)
  end)

  it('shows the whole message if it just fits, also with wide characters', function()
    local path = new_file('one\n', '日本')
    open(path)
    local message = ('"%s" 1L, 4B written'):format(path)
    local other_columns = api.nvim_get_option_value('columns', {}) - api.nvim_get_vvar('echospace')
    command('set columns=' .. n.fn.strwidth(message) + other_columns)
    eq(message, n.exec_capture('write'))
  end)

  it('shows no message after :silent, and only the error after a failure', function()
    local screen = Screen.new(200, 5)
    local path = open_one()
    command('silent write')
    screen:expect({ any = 'one', none = 'written' })
    on_remote_buf(path, 'autocmd BufWritePre * throw "boom"')
    feed(':write<CR>')
    screen:expect({ any = 'cannot save .*: boom', none = 'written' })
  end)

  it('saves from insert mode', function()
    local path = open_one()
    feed('A two<Cmd>write<CR>')
    expect_saved(path, 'one two\n')
    feed(' three<Cmd>write<CR>')
    expect_saved(path, 'one two three\n')
    eq('i', api.nvim_get_mode().mode)
  end)

  it('saves special text exactly', function()
    local path = open_one()
    local lines = { '日本語 👨‍👩‍👧', 'a\0b', '', '\255', "]]'%s|\\n", '' }
    api.nvim_buf_set_lines(0, 0, -1, true, lines)
    command('write')
    expect_saved(path, table.concat(lines, '\n') .. '\n')
  end)

  it('creates a missing file, also with special characters in its name', function()
    local path = t.tmpname(false) .. ' %[1] {a,b} $HOME ~ #'
    open(path)
    set_line_and('new', 'write')
    expect_saved(path, 'new\n')
  end)

  it('saves unsaved text of the remote', function()
    local path = new_file('one\n')
    on_remote(function(p)
      vim.cmd.edit(p)
      vim.api.nvim_buf_set_lines(0, -1, -1, true, { 'unsaved' })
    end, path)
    open(path)
    command('write')
    expect_saved(path, 'one\nunsaved\n')
  end)

  it('lets undo go back over a save, which gives an unsaved change', function()
    local path = open_one()
    set_line_and('two', 'write')
    feed('u')
    eq({ 'one' }, n.buf_lines(0))
    eq(true, is_modified())
    command('write')
    expect_saved(path, 'one\n')
  end)

  it('keeps the encoding of the remote file', function()
    local path = new_file('\233\n')
    open(path)
    feed('A!<Esc>')
    command('write')
    eq('\233!\n', read(path))
  end)

  it('keeps the line ends of the remote file', function()
    local path = new_file('one\r\ntwo\r\n')
    open(path)
    eq({ 'one', 'two' }, n.buf_lines(0))
    feed('A!<Esc>')
    command('write')
    eq('one!\r\ntwo\r\n', read(path))
    feed('A!<Esc>')
    command('write')
    eq('one!!\r\ntwo\r\n', read(path))
  end)

  it('fails if a character is not in the encoding of the remote file', function()
    local path = new_file('\233\n')
    open(path)
    feed('A日<Esc>')
    expect_refused('write', not_saved, path)
  end)

  describe('without "!" refuses', function()
    for name, case in pairs({
      ['if the remote text was changed'] = 'call setline(1, "remote")',
      ['if the remote text was changed and saved'] = 'call setline(1, "remote") | write',
      ['if the remote buffer was unloaded'] = 'bunload!',
      ['if the remote buffer was wiped out'] = 'bwipeout!',
      ['if the remote buffer was renamed'] = 'file Xother',
    }) do
      it(name .. ', and "!" overwrites', function()
        local path = open_one()
        on_remote_buf(path, case)
        local text, lines = read(path), remote_lines(path)
        feed('ccmine<Esc>')
        expect_refused('write', changed, path)
        eq({ text, lines }, { read(path), remote_lines(path) })

        command('write!')
        expect_saved(path, 'mine\n')
        feed('A more<Esc>')
        flush()
        eq({ 'mine more' }, remote_lines(path))
        command('write')
        expect_saved(path, 'mine more\n')
      end)
    end

    for name, change in pairs({
      ['if the file was changed'] = function(path)
        t.write_file(path, 'other\n', true)
      end,
      -- With the old time and size, only the text tells.
      ['if the file was changed within the resolution of file times'] = function(path)
        local stat = assert(vim.uv.fs_stat(path))
        t.write_file(path, 'two\n', true)
        assert(vim.uv.fs_utime(path, stat.atime.sec, stat.mtime.sec))
      end,
      ['if the file was deleted'] = function(path)
        assert(os.remove(path))
      end,
    }) do
      it(name .. ', and "!" overwrites', function()
        local path = open_one()
        feed('A mine<Esc>')
        flush()
        change(path)
        local text = read(path)
        expect_refused('write', changed, path)
        expect_refused('write', changed, path)
        eq(text, read(path))

        command('write!')
        expect_saved(path, 'one mine\n')
        feed('A more<Esc>')
        command('write')
        expect_saved(path, 'one mine more\n')
      end)
    end

    it('if an empty file was deleted', function()
      local path = new_file('')
      open(path)
      assert(os.remove(path))
      expect_refused('write', changed, path)
      eq(nil, read(path))
    end)

    it('if a missing file was created', function()
      local path = t.tmpname(false)
      open(path)
      t.write_file(path, 'other\n', true)
      feed('ccmine<Esc>')
      expect_refused('write', changed, path)
      eq('other\n', read(path))
      command('write!')
      expect_saved(path, 'mine\n')
    end)

    it('if a missing file was created and cannot be read', function()
      t.skip(t.is_os('win'), 'N/A: file permissions are POSIX-only')
      t.skip(vim.uv.getuid() == 0, 'root ignores file permissions')
      local path = t.tmpname(false)
      open(path)
      t.write_file(path, 'other\n', true)
      assert(vim.uv.fs_chmod(path, tonumber('200', 8)))
      expect_refused('write', 'not a readable file', path)
      assert(vim.uv.fs_chmod(path, tonumber('600', 8)))
      eq('other\n', read(path))
    end)

    it('if the file is read-only', function()
      t.skip(t.is_os('win'), 'N/A: file permissions are POSIX-only')
      t.skip(vim.uv.getuid() == 0, 'root ignores file permissions')
      local path = open_one()
      assert(vim.uv.fs_chmod(path, tonumber('444', 8)))
      feed('ccmine<Esc>')
      expect_refused('write', 'the file is read%-only %(use :w! to override%)', path)
      eq('one\n', read(path))
      assert(vim.uv.fs_chmod(path, tonumber('644', 8)))
      command('write')
      expect_saved(path, 'mine\n')
    end)

    it("if 'readonly' is set on the remote", function()
      local path = open_one()
      on_remote_buf(path, 'set readonly')
      expect_refused('write', 'the file is read%-only %(use :w! to override%)', path)
      command('write!')
      expect_saved(path, 'one\n')
    end)
  end)

  it('refuses, also with "!", if the file became a named pipe', function()
    t.skip(t.is_os('win'), 'N/A: no named pipes in the file system')
    local path = open_one()
    assert(os.remove(path))
    eq(0, os.execute('mkfifo ' .. path))
    n.exec_lua(function()
      require('nvim.remotesync')._timeout = 2000 -- Reading the pipe would block.
    end)
    expect_refused('write', 'not a readable file', path)
    expect_refused('write!', 'not a readable file', path)
  end)

  it('refuses if an empty file was deleted and then opened by another local Nvim', function()
    local path = new_file('')
    open(path)
    assert(os.remove(path))
    local other = n.new_session(true)
    exec_lua_in(other, 2, function(a, p)
      require('nvim.remotesync').open(a, p)
    end, addr, path)
    feed('ccmine<Esc>')
    expect_refused('write', changed, path)
    eq(nil, read(path))
    other:close()
  end)

  it('refuses if another local Nvim saved the same file', function()
    local path = open_one()
    local other = n.new_session(true)
    exec_lua_in(other, 2, function(a, p)
      require('nvim.remotesync').open(a, p)
      vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'other' })
      vim.cmd.write()
    end, addr, path)
    eq('other\n', read(path))
    feed('ccmine<Esc>')
    expect_refused('write', changed, path)
    eq('other\n', read(path))
    other:close()
  end)

  describe('after the file was closed locally and changed by another program', function()
    it('works on the new text', function()
      local path = open_one()
      command('bwipeout')
      t.write_file(path, 'other\n', true)
      open(path)
      eq({ 'other' }, n.buf_lines(0))
      feed('A mine<Esc>')
      command('write')
      expect_saved(path, 'other mine\n')
    end)

    it('refuses if the remote kept unsaved edits', function()
      local path = open_one()
      feed('A mine<Esc>')
      flush()
      command('bwipeout!')
      t.write_file(path, 'other\n', true)
      open(path)
      eq({ 'one mine' }, n.buf_lines(0))
      expect_refused('write', changed, path)
      eq('other\n', read(path))
    end)
  end)

  describe('with an autocommand on the remote', function()
    for name, autocmd in pairs({
      ['before'] = 'BufWritePre * silent %s/x/y/ | call append(0, "top")',
      ['after'] = 'BufWritePost * silent %s/x/y/ | call append(0, "top") | noautocmd write',
    }) do
      it(('which changes the text %s writing, takes the result over'):format(name), function()
        local path = new_file('a\nb\nc\n')
        open(path)
        on_remote_buf(path, 'autocmd ' .. autocmd)
        feed('jAx<Esc>')
        command('write')
        expect_saved(path, 'top\na\nby\nc\n')
        flush() -- The result is not sent back, which would count as a change.
        eq({ 'top', 'a', 'by', 'c' }, remote_lines(path))

        feed('u')
        eq({ 'a', 'bx', 'c' }, n.buf_lines(0))
        eq(true, is_modified())
        on_remote_buf(path, 'autocmd! BufWritePre,BufWritePost')
        command('write')
        expect_saved(path, 'a\nbx\nc\n')
      end)
    end

    it('which changes the text, lets undo give unsaved text, also without local edits', function()
      local path = open_one()
      on_remote_buf(path, 'autocmd BufWritePre * call setline(1, "formatted")')
      command('write')
      expect_saved(path, 'formatted\n')
      feed('u')
      eq({ 'one' }, n.buf_lines(0))
      eq(true, is_modified())
      feed('<C-R>')
      expect_saved(path, 'formatted\n')
      feed('u')
      on_remote_buf(path, 'autocmd! BufWritePre')
      n.expect_exit(command, 'xit')
      eq('one\n', read(path))
    end)

    it('which changes another line, keeps the cursor and the marks in place', function()
      local path = new_file('a\nb\nc\n')
      open(path)
      on_remote_buf(path, 'autocmd BufWritePre * 3s/$/ long')
      feed('jAbbb<Esc>')
      local ns = api.nvim_create_namespace('test')
      local mark = api.nvim_buf_set_extmark(0, ns, 1, 2, {})
      command('write')
      expect_saved(path, 'a\nbbbb\nc long\n')
      eq({ 2, 3 }, api.nvim_win_get_cursor(0))
      eq({ 1, 2 }, api.nvim_buf_get_extmark_by_id(0, ns, mark, {}))
    end)

    it("which changes the text, works if 'modifiable' is off", function()
      local path = open_one()
      on_remote_buf(path, 'autocmd BufWritePre * call setline(1, "formatted")')
      command('set nomodifiable | write')
      expect_saved(path, 'formatted\n')
    end)

    it('which fails before writing, gives the reason and leaves the file as it is', function()
      local path = open_one()
      on_remote_buf(path, 'autocmd BufWritePre * throw "boom"')
      feed('ccmine<Esc>')
      expect_refused('write', 'BufWritePre Autocommands for ".*": boom', path)
      eq('one\n', read(path))
      on_remote_buf(path, 'autocmd! BufWritePre')
      command('write')
      expect_saved(path, 'mine\n')
    end)

    it('which fails after another program changed the file, still refuses without "!"', function()
      local path = open_one()
      on_remote(function(p)
        vim.api.nvim_create_autocmd('BufWritePre', {
          once = true,
          callback = function()
            vim.fn.writefile({ 'somebody else' }, p)
            error('boom', 0)
          end,
        })
      end, path)
      feed('ccmine<Esc>')
      expect_refused('write', '.*boom', path)
      expect_refused('write', changed, path)
      eq('somebody else\n', read(path))
    end)

    it('which fails after writing, gives the reason, and can be saved again', function()
      local path = open_one()
      on_remote_buf(path, 'autocmd BufWritePost * throw "boom"')
      feed('ccmine<Esc>')
      expect_refused('write', 'BufWritePost Autocommands for ".*": boom', path)
      eq('mine\n', read(path))
      -- The file no longer has the opened text, so that is not saved either.
      feed('u')
      eq({ 'one' }, n.buf_lines(0))
      eq(true, is_modified())
      feed('<C-R>')
      eq(true, is_modified())
      command('earlier 1')
      eq({ 'one' }, n.buf_lines(0))
      eq(true, is_modified())
      on_remote_buf(path, 'autocmd! BufWritePost')
      command('write')
      expect_saved(path, 'one\n')
      feed('<C-R>')
      eq({ 'mine' }, n.buf_lines(0))
      eq(true, is_modified())
      feed('u')
      expect_saved(path, 'one\n')
    end)

    it('which renames the buffer, so that another file is written, reports a failure', function()
      local path = open_one()
      local other = t.tmpname(false)
      on_remote_buf(path, 'autocmd BufWritePre * ++once file ' .. other)
      feed('ccmine<Esc>')
      expect_refused('write', closed, path)
      eq({ 'one\n', 'mine\n' }, { read(path), read(other) })
      command('write!')
      expect_saved(path, 'mine\n')
    end)

    for _, cmd in ipairs({ 'bdelete!', 'bunload!', 'bwipeout!' }) do
      it(('which runs :%s after writing, reports a failure'):format(cmd), function()
        local path = open_one()
        on_remote_buf(path, 'split | autocmd BufWritePost * ++once ' .. cmd)
        feed('ccmine<Esc>')
        expect_refused('write', closed, path)
        eq({ 'mine' }, n.buf_lines(0))
        command('write!')
        expect_saved(path, 'mine\n')
      end)
    end

    it(
      'which renames the buffer after reading, does not let :write! overwrite that file',
      function()
        local path = open_one()
        local other = new_file('other\n')
        on_remote_buf(path, 'bunload! | autocmd BufReadPost * ++once file ' .. other)
        feed('ccmine<Esc>')
        expect_refused('write!', 'an autocommand on the remote closed or renamed the buffer', path)
        eq({ 'one\n', 'other\n' }, { read(path), read(other) })
        command('write!')
        expect_saved(path, 'mine\n')
      end
    )

    it('which closes the buffer after reading, makes :write! fail and keeps both texts', function()
      local path = open_one()
      on_remote_buf(path, 'split | autocmd BufReadPost * ++once bunload!')
      t.write_file(path, 'other\n', true) -- So "!" loads it again.
      expect_refused('write!', 'an autocommand on the remote closed or renamed the buffer', path)
      eq('other\n', read(path))
      command('write!')
      expect_saved(path, 'one\n')
    end)

    it('which loads the buffer again after writing, can be followed by more edits', function()
      local path = open_one()
      on_remote_buf(path, 'split | autocmd BufWritePost * let b = bufnr() | bunload! | exe "buf" b')
      feed('ccmine<Esc>')
      command('write')
      expect_saved(path, 'mine\n')
      feed('A more<Esc>')
      command('write')
      expect_saved(path, 'mine more\n')
    end)

    it("which wipes out the buffer before writing, gives Nvim's reason", function()
      local path = open_one()
      on_remote_buf(path, 'split | autocmd BufWritePre * ++once bwipeout!')
      feed('ccmine<Esc>')
      expect_refused('write', 'E203: .*', path)
      eq('one\n', read(path))
    end)

    it('which replaces writing but does not save, reports a failure', function()
      local path = open_one()
      on_remote_buf(path, 'autocmd BufWriteCmd * let g:called = 1')
      feed('ccmine<Esc>')
      expect_refused('write', not_saved, path)
      eq('one\n', read(path))
    end)
  end)

  it('gives the reason if the folder is missing, and works once it exists', function()
    local dir = t.tmpname(false)
    t.finally(function()
      n.rmdir(dir)
    end)
    local path = dir .. '/file'
    open(path)
    feed('ccmine<Esc>')
    expect_refused('write', "E212: Can't open file for writing: .*", path)
    n.mkdir_p(dir)
    command('write')
    expect_saved(path, 'mine\n')
  end)

  for name, cmd in pairs({
    ['the file was changed'] = 'call writefile(["other"], expand("%"))',
    ['the remote text was changed'] = 'call setline(1, "remote")',
    -- The new buffer can have the same 'changedtick' as the old one.
    ['the remote buffer was wiped out'] = 'call writefile(["other"], expand("%")) | bwipeout!',
  }) do
    it(('still refuses without "!" after a failed :write! if %s'):format(name), function()
      local path = open_one()
      feed('A mine<Esc>')
      flush()
      on_remote_buf(path, 'autocmd BufWritePre * throw "boom"')
      on_remote_buf(path, cmd)
      local text = read(path)
      expect_refused('write!', 'BufWritePre .*: boom', path)
      remote:request('nvim_command', 'autocmd! BufWritePre')
      expect_refused('write', changed, path)
      eq(text, read(path))
    end)
  end

  describe('after a failed :write! over the change of another program, :edit!', function()
    --- @return string path
    local function fail_to_overwrite()
      local path = open_one()
      t.write_file(path, 'theirs\n', true)
      on_remote_buf(path, 'autocmd BufWritePre * ++once throw "boom"')
      expect_refused('write!', 'BufWritePre .*: boom', path)
      command('edit!')
      eq({ 'one' }, n.buf_lines(0))
      eq(true, is_modified())
      return path
    end

    it('does not let :write overwrite it', function()
      local path = fail_to_overwrite()
      expect_refused('write', changed, path)
      eq('theirs\n', read(path))
      command('write!')
      expect_saved(path, 'one\n')
    end)

    it('is not needed if :write! did not write, as :write is still refused', function()
      local path = open_one()
      t.write_file(path, 'theirs\n', true)
      on_remote_buf(path, 'autocmd BufWriteCmd * ++once let g:called = 1')
      expect_refused('write!', not_saved, path)
      expect_refused('write', changed, path)
      eq('theirs\n', read(path))
    end)

    it('does not let another local Nvim overwrite it', function()
      local path = fail_to_overwrite()
      local other = n.new_session(true)
      local ok, err, modified = unpack(exec_lua_in(other, 2, function(a, p)
        require('nvim.remotesync').open(a, p)
        local modified = vim.bo.modified
        local ok, err = pcall(vim.cmd.write)
        return { ok, err, modified }
      end, addr, path))
      eq({ false, true }, { ok, modified })
      matches('something else changed it on the remote', err)
      eq('theirs\n', read(path))
      other:close()
    end)
  end)

  describe('if the remote does not answer in time,', function()
    --- @param timeout integer
    local function set_timeout(timeout)
      n.exec_lua(function(ms)
        require('nvim.remotesync')._timeout = ms
      end, timeout)
    end

    local unknown = 'no answer, the file may or may not have been saved: '
      .. 'Request timed out after 100 ms.*'

    it('fails, typing goes on, and a later :write works', function()
      local path = open_one()
      freeze()
      set_timeout(100)
      feed('cctwo<Esc>')
      expect_refused('write', unknown, path)
      feed('A three<Esc>')
      eq({ 'two three' }, n.buf_lines(0))
      eq('one\n', read(path))
      thaw()
      set_timeout(10000)
      command('write')
      expect_saved(path, 'two three\n')
      feed('A four<Esc>')
      flush()
      eq({ 'two three four' }, remote_lines(path))
    end)

    it('and changes the text while saving, later edits do not mix with that', function()
      local path = open_one()
      on_remote_buf(path, 'autocmd BufWritePre * call append(0, "top")')
      freeze()
      set_timeout(100)
      expect_refused('write', unknown, path)
      thaw()
      feed('A two<Esc>')
      flush()
      eq({ 'top', 'one' }, remote_lines(path))
      set_timeout(10000)
      command('write')
      expect_saved(path, 'top\none two\n')
    end)
  end)

  it('fails if the connection is lost while the remote saves', function()
    local path = open_one()
    on_remote(function()
      require('nvim.remotesync')._remote_save = function()
        vim.cmd('qall!')
      end
    end)
    feed('A two<Esc>')
    expect_refused('write', 'no answer, the file may or may not have been saved: .*', path)
    expect_refused('write', 'connection failed.*', path)
    eq('one\n', read(path))
  end)

  it('that failed can be followed by :bwipeout!', function()
    local path = open_one()
    on_remote_buf(path, 'autocmd BufWritePre * throw "boom"')
    feed('ccmine<Esc>')
    expect_refused('write', '.*boom', path)
    feed('A not sent<Esc>')
    flush()
    command('bwipeout!')
    retry(nil, nil, function()
      eq({ {}, {} }, { socket_chans(), socket_chans(remote) })
    end)
    eq({ 'mine' }, remote_lines(path))
    eq('one\n', read(path))
  end)

  it('that failed can be followed by :saveas, which Nvim refuses, without losing text', function()
    local path = open_one()
    on_remote_buf(path, 'autocmd BufWritePre * throw "boom"')
    feed('ccmine<Esc>')
    expect_refused('write', '.*boom', path)
    local copy = t.tmpname(false)
    matches('E676: No matching autocommands', t.pcall_err(command, 'saveas ' .. copy))
    feed('A more<Esc>')
    flush()
    eq({ 'mine more' }, n.buf_lines(0))
    eq({ 'mine' }, remote_lines(path)) -- The buffer has another name now.
    eq({ 'one\n' }, { read(path), read(copy) })
    eq(true, is_modified())
  end)

  it('fails if the connection is lost, and typing goes on', function()
    local path = open_one()
    remote:close()
    retry(nil, nil, function()
      eq({}, socket_chans())
    end)
    for _, cmd in ipairs({ 'write', 'write!' }) do
      expect_refused(cmd, 'connection failed.*', path)
    end
    feed('A two<Esc>')
    eq({ 'one two' }, n.buf_lines(0))
    eq('one\n', read(path))
  end)

  it(':wq to a remote name does not quit if the buffer is not connected', function()
    local path = open_one()
    command('noautocmd edit!')
    command('set nomodified')
    expect_refused('wq', 'this buffer is not connected to the remote file', path)
    local other = api.nvim_buf_get_name(0) .. '2'
    command('enew')
    expect_refused('wq ' .. n.fn.fnameescape(other), 'this buffer is .*', path .. '2')
    eq('one\n', read(path))
  end)

  for _, cmd in ipairs({ 'noautocmd edit!', 'noautocmd bunload! | noautocmd buffer #' }) do
    it(('never saves the empty buffer after :%s'):format(cmd), function()
      command('edit Xfirst')
      local path = open_one()
      command(cmd)
      eq({ '' }, n.buf_lines(0))
      expect_refused('write!', 'this buffer is not connected to the remote file', path)
      eq('one\n', read(path))
    end)
  end

  for _, cmd in ipairs({ 'wq', 'xit' }) do
    it((':%s saves and exits'):format(cmd), function()
      local path = open_one()
      feed('A two<Esc>')
      n.expect_exit(command, cmd)
      eq('one two\n', read(path))
    end)
  end

  for _, cmd in ipairs({ 'wq', 'wq!', 'xit', 'wqall' }) do
    it((':%s does not close the window if saving fails'):format(cmd), function()
      local path = open_one()
      feed('A two<Esc>')
      on_remote_buf(path, 'autocmd BufWritePre * throw "boom"')
      command('split')
      matches('boom', t.pcall_err(command, cmd))
      eq(2, #api.nvim_list_wins())
      eq({ 'one two' }, n.buf_lines(0))
      eq(true, is_modified())
    end)
  end

  it(':wqall! does not exit if the remote refuses, and keeps the text of all files', function()
    local copy = new_file('local\n')
    command('edit ' .. n.fn.fnameescape(copy))
    feed('A changed<Esc>')
    local path = open_one()
    on_remote_buf(path, 'call setline(1, "remote") | write')
    feed('ccmine<Esc>')
    expect_refused('wqall!', changed, path)
    eq({ 'local changed\n', 'remote\n' }, { read(copy), read(path) })
  end)

  it(':wq does not exit if saving fails, also without local changes', function()
    local path = open_one()
    on_remote_buf(path, 'call setline(1, "remote")')
    expect_refused('wq', changed, path)
  end)

  it(':wall saves all remote buffers once, also hidden ones', function()
    local path1 = open_one()
    feed('A first<Esc>')
    local path2 = open_one()
    feed('A second<Esc>')
    on_remote_buf(path1, 'let g:count = 0 | autocmd BufWritePre * let g:count += 1')
    local messages = n.exec_capture('wall')
    eq({ true, 2 }, { remote:request('nvim_get_var', 'count') })
    eq(2, select(2, messages:gsub(' written', '')))
    expect_saved(path2, 'one second\n')
    command('buffer #')
    expect_saved(path1, 'one first\n')
  end)

  it('to another name writes a local copy, and leaves the remote file as it is', function()
    local path = open_one()
    local copy = t.tmpname(false)
    set_line_and('mine', 'write ' .. copy)
    eq({ 'mine\n', 'one\n' }, { read(copy), read(path) })
    eq(true, is_modified())
    command('write')
    expect_saved(path, 'mine\n')
  end)

  it('to another remote name fails', function()
    local path = open_one()
    local other = new_file('other\n')
    local name = api.nvim_buf_get_name(0):sub(1, -#path - 1) .. other
    expect_refused(
      'write! ' .. n.fn.fnameescape(name),
      'this buffer is not connected to the remote file',
      other
    )
    eq({ 'one\n', 'other\n' }, { read(path), read(other) })
  end)

  for name, cmd in pairs({
    ['a part of the text'] = '1write!',
    ['appending'] = 'write >>',
    ['a renamed buffer'] = 'file Xmine | write!',
  }) do
    it(('refuses %s'):format(name), function()
      local path = new_file('one\ntwo\n')
      open(path)
      matches('E676: No matching autocommands', t.pcall_err(command, cmd))
      flush()
      eq('one\ntwo\n', read(path))
    end)
  end

  for name, answer in pairs({
    ['nothing'] = 'vim.NIL',
    ['a string'] = '"x"',
    ['an empty table'] = '{}',
    ['a size of the wrong type'] = '{ size = "1" }',
    ['a text of the wrong type'] = '{ size = 1, text = 5 }',
    ['an error of the wrong type'] = '{ err = {} }',
  }) do
    it('reports a failure if the remote answers with ' .. name, function()
      local path = open_one()
      n.exec_lua(('vim.rpcrequest = function() return %s end'):format(answer))
      expect_refused('write', 'malformed answer from the remote', path)
    end)
  end

  it('shows a long error of the remote as one short line', function()
    local path = open_one()
    on_remote(function()
      require('nvim.remotesync')._remote_save = function()
        error('boom\n' .. ('x'):rep(1e6), 0)
      end
    end)
    expect_refused('write', 'boom', path)
  end)

  it('shows control characters in an error of the remote as spaces', function()
    local path = open_one()
    on_remote(function()
      require('nvim.remotesync')._remote_save = function()
        error('boom\rfake\27[2J\tmore', 0)
      end
    end)
    expect_refused('write', 'boom fake %[2J more', path)
  end)

  it('never asks a question on the remote', function()
    remote:request('nvim_ui_attach', 20, 5, { rgb = true })
    -- A message which is wider than the screen makes Nvim wait for a key.
    remote:request('nvim_command', 'set confirm shortmess=')
    local path = open_one()
    t.write_file(path, 'other\n', true)
    expect_refused('write', changed, path)
    command('write!')
    expect_saved(path, 'one\n')
    local _, mode = remote:request('nvim_get_mode')
    eq(false, mode.blocking)
  end)
end)
