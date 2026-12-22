-- Tests for require('nvim.remotesync').open(), with a second Nvim as the remote.

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')
local remotesync = require('test.functional.plugin.remotesync.testutil')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, matches, retry = t.eq, t.matches, t.retry
local api, command, feed = n.api, n.command, n.feed
local new_file, on_remote, open = remotesync.new_file, remotesync.on_remote, remotesync.open
local remote_tick, socket_chans = remotesync.remote_tick, remotesync.socket_chans

describe('remotesync open()', function()
  local remote --- @type test.Session
  local addr --- @type string

  before_each(function()
    remote, addr = remotesync.start()
  end)

  after_each(function()
    remote:close()
  end)

  --- Gets what a failed open() must leave as it was.
  local function state()
    return n.exec_lua(function()
      return {
        bufs = vim.api.nvim_list_bufs(),
        chans = vim.api.nvim_list_chans(),
        layout = vim.fn.winlayout(),
        shown = vim.fn.tabpagebuflist(),
        text = vim.api.nvim_buf_get_lines(0, 0, -1, true),
        win = vim.api.nvim_get_current_win(),
      }
    end)
  end

  --- Checks that open() leaves everything as it was, and raises an error which names the file, the
  --- server and a reason matching `pattern`.
  ---
  --- @param pattern string
  --- @param path string
  --- @param other_addr? string
  local function expect_error(pattern, path, other_addr)
    local server = other_addr or addr
    local before = state()
    local ok, err = n.exec_lua(function(a, p)
      return pcall(require('nvim.remotesync').open, a, p)
    end, server, path)
    eq(false, ok)
    local prefix = ('cannot open %s on %s: '):format(path, server)
    eq(prefix, err:sub(1, #prefix))
    matches(pattern, err:sub(#prefix + 1))
    retry(nil, nil, function()
      eq(before, state())
    end)
  end

  --- Takes the name of the current buffer apart.
  ---
  --- @return string server
  --- @return string path
  local function name_parts()
    local server, path = api.nvim_buf_get_name(0):match('^remotesync://([^/]+)/(.+)$')
    return vim.uri.decode(server), path
  end

  --- Replaces the function which answers open() on the remote.
  ---
  --- @param code string Body of the function.
  local function set_answer(code)
    on_remote(function(c)
      require('nvim.remotesync')._remote_open = assert(loadstring(c))
    end, code)
  end

  --- Makes the remote answer open() with this file.
  ---
  --- @param path string
  --- @param text string
  local function set_file(path, text)
    set_answer(('return { id = "x", path = %q, text = %q, modified = false }'):format(path, text))
  end

  it('shows a file in the current window', function()
    local path = new_file('one\ntwo\n')
    command('set swapfile | split')
    local before = state()
    local buf = open(path)
    eq({ 'one', 'two' }, n.buf_lines(0))
    eq(buf, api.nvim_get_current_buf())
    eq({ addr, path }, { name_parts() })
    eq('acwrite', api.nvim_get_option_value('buftype', { buf = buf }))
    eq(true, api.nvim_get_option_value('buflisted', { buf = buf }))
    eq(false, api.nvim_get_option_value('swapfile', { buf = buf }))
    eq(false, api.nvim_get_option_value('modified', { buf = buf }))
    eq(1, #socket_chans())

    local after = state()
    eq({ before.layout, before.win }, { after.layout, after.win })
  end)

  for name, case in pairs({
    ['an empty file'] = { '', { '' } },
    ['white space and empty lines'] = { '\n\tx  \n\n', { '', '\tx  ', '' } },
    ['multibyte text'] = {
      '日本語 🎉👨‍👩‍👧\n',
      { '日本語 🎉👨‍👩‍👧' },
    },
    ['a NUL byte'] = { 'a\0b\n', { 'a\0b' } },
  }) do
    it('keeps the exact text of ' .. name, function()
      open(new_file(case[1]))
      eq(case[2], n.buf_lines(0))
    end)
  end

  it('shows unsaved text of the remote, also if it is not valid UTF-8', function()
    local path = new_file('saved\n')
    on_remote(function(p)
      vim.cmd.edit(p)
      vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'a \128 \195( \255\254' })
    end, path)
    open(path)
    eq({ 'a \128 \195( \255\254' }, n.buf_lines(0))
    eq(true, api.nvim_get_option_value('modified', {}))
  end)

  it('does not load a file again on the remote if its buffer is up to date', function()
    local path = new_file('one\n')
    on_remote(function(p)
      vim.cmd.edit(p)
      vim.cmd.enew()
    end, path)
    local before = remote_tick(path)
    open(path)
    eq(before, remote_tick(path))
  end)

  it('shows the new text of a file which the remote loaded before it changed', function()
    local path = new_file('one\n')
    on_remote(function(p)
      vim.cmd.edit(p)
    end, path)
    t.write_file(path, 'two\n', true)
    open(path)
    eq({ 'two' }, n.buf_lines(0))
  end)

  it('shows the text of a file which was missing when it was opened before', function()
    local path = t.tmpname(false)
    open(path)
    command('bwipeout')
    t.write_file(path, 'new\n', true)
    open(path)
    eq({ 'new' }, n.buf_lines(0))
  end)

  it('lets undo go back to the opened text, and no further', function()
    open(new_file('text\n'))
    feed('Amore<Esc>')
    eq({ 'textmore' }, n.buf_lines(0))
    feed('uu')
    eq({ 'text' }, n.buf_lines(0))
  end)

  for name, prefix in pairs({ ['a relative path'] = '../%s/', ['`~`'] = '~/' }) do
    it('resolves ' .. name .. ' on the remote', function()
      local path = new_file('text\n')
      local dir = vim.fs.dirname(path)
      on_remote(function(d)
        vim.api.nvim_set_current_dir(d)
        vim.env.HOME = d
      end, dir)
      open(prefix:format(vim.fs.basename(dir)) .. vim.fs.basename(path))
      eq({ addr, path }, { name_parts() })
      eq({ 'text' }, n.buf_lines(0))
    end)
  end

  it('keeps the exact path in the buffer name', function()
    for _, path in ipairs({ '/f', 'C:/dir/f', '/C:/f', '//f', '/a%2fb c#d?e' }) do
      set_file(path, '')
      open('')
      eq({ addr, path }, { name_parts() })
    end
  end)

  it("works if 'modifiable' is off by default, and leaves it off", function()
    command('set nomodifiable')
    open(new_file('text\n'))
    eq({ 'text' }, n.buf_lines(0))
    eq(false, api.nvim_get_option_value('modifiable', {}))
  end)

  for _, event in ipairs({ 'FileType', 'BufWinEnter', 'BufEnter' }) do
    it(
      ('opens the file and shows the error if a local autocommand for %s fails'):format(event),
      function()
        command(('filetype on | autocmd %s * ++once throw "boom"'):format(event))
        local path = new_file('text\n', '.lua')
        local buf = open(path)
        matches('boom', n.exec_capture('messages'))
        eq(buf, api.nvim_get_current_buf())
        eq({ 'text' }, n.buf_lines(0))
        eq(1, #socket_chans())
        feed('A!<Esc>')
        command('write')
        eq('text!\n', (t.read_file(path)))
      end
    )
  end

  it('treats other buffers as :edit does', function()
    local first = api.nvim_get_current_buf()
    local buf = open(new_file('text\n'))
    eq(first, buf) -- An empty buffer without a name is used again.
    open(new_file('other\n'))
    eq(buf, n.fn.bufnr('#'))
    eq(2, #api.nvim_list_bufs())
  end)

  it('works if an autocommand moves the new buffer to another window', function()
    command('edit Xmain')
    local main = api.nvim_get_current_win()
    command('topleft vnew | set buftype=nofile | call setline(1, "tree")')
    local side = { api.nvim_get_current_win(), api.nvim_get_current_buf() }
    n.exec_lua(function(main_win, side_win, side_buf) -- As file explorers do.
      vim.api.nvim_create_autocmd('BufWinEnter', {
        nested = true,
        callback = function()
          local buf = vim.api.nvim_win_get_buf(side_win)
          if buf ~= side_buf then
            vim.api.nvim_win_set_buf(side_win, side_buf)
            vim.api.nvim_win_set_buf(main_win, buf)
            vim.api.nvim_set_current_win(main_win)
          end
        end,
      })
    end, main, unpack(side))
    local path = new_file('text\n')
    local buf = open(path)
    eq(buf, api.nvim_win_get_buf(main))
    eq({ 'text' }, n.buf_lines(buf))
    eq({ side[2], { 'tree' } }, { api.nvim_win_get_buf(side[1]), n.buf_lines(side[2]) })
    api.nvim_set_current_win(main)
    feed('A!<Esc>')
    command('write')
    eq('text!\n', (t.read_file(path)))
  end)

  for name, case in pairs({
    ['a file'] = { 'one\ntwo\n', { 'one', 'two' } },
    ['an empty file'] = { '', { '' } },
    ['a missing file'] = { false, { '' } },
  }) do
    it(('opens %s if a FileType autocommand fails on the remote'):format(name), function()
      remote:request('nvim_command', 'filetype on | autocmd FileType lua throw "boom"')
      local path = t.tmpname(false) .. '.lua'
      os.remove(path) -- With "--repeat" the names repeat.
      if case[1] then
        t.write_file(path, case[1], true)
      end
      open(path)
      eq(case[2], n.buf_lines(0))
      feed('ccmine<Esc>')
      command('write')
      eq('mine', (t.read_file(path)):match('^%w+'))
    end)
  end

  it('takes special characters in a path literally', function()
    local path = new_file('text\n', ' %[1] {a,b} $HOME ~ # 日本')
    open(path)
    eq({ addr, path }, { name_parts() })
    eq({ 'text' }, n.buf_lines(0))
  end)

  it('gives an empty buffer for a missing file, without creating it', function()
    local path = t.tmpname(false)
    open(path)
    eq({ '' }, n.buf_lines(0))
    eq(false, api.nvim_get_option_value('modified', {}))
    eq(nil, vim.uv.fs_stat(path))
  end)

  for name, case in pairs({
    ['the name'] = { '/f.lua', '', 'lua' },
    ['the whole path'] = { '/etc/a2ps.cfg', '', 'a2ps' },
    ['the text'] = { '/f', '#!/bin/python', 'python' },
  }) do
    it("detects 'filetype' from " .. name, function()
      command('filetype plugin on')
      set_file(case[1], case[2])
      open('')
      eq(case[3], api.nvim_get_option_value('filetype', {}))
    end)
  end

  it('does not run other BufRead autocommands of the user', function()
    command('filetype on | autocmd BufRead * let g:read = 1')
    open(new_file(''))
    eq(0, n.fn.exists('g:read'))
  end)

  it('never runs modelines, not even later', function()
    command('filetype on | set modeline')
    open(new_file('vim: set tabstop=3 :\n'))
    eq(8, api.nvim_get_option_value('tabstop', {}))
    command('filetype detect')
    eq(8, api.nvim_get_option_value('tabstop', {}))
  end)

  for name, cmd in pairs({
    ['a named'] = 'edit Xmine | call setline(1, "mine") | set nomodified',
    ['an unnamed'] = 'enew | call setline(1, "mine") | set nomodified',
    ['an empty named'] = 'edit Xmine',
    ['an emptied unnamed'] = 'enew | call setline(1, "mine") | 1delete',
  }) do
    it(('never takes over %s buffer to which an autocommand switches'):format(name), function()
      command(cmd)
      local mine = api.nvim_get_current_buf()
      local before = n.buf_lines(mine)
      command(('autocmd BufEnter * buffer %d'):format(mine))
      local buf = open(new_file('text\n'))
      eq({ before, { 'text' } }, { n.buf_lines(mine), n.buf_lines(buf) })
      eq(mine, api.nvim_get_current_buf())
    end)
  end

  it('opens a file again only after its buffer was unloaded', function()
    local path = new_file('text\n')
    local buf = open(path)
    expect_error('^it is already open$', path)
    for _, cmd in ipairs({ 'bdelete ', 'bdelete! ', 'bwipeout! ' }) do
      command(cmd .. buf)
      buf = open(path)
      eq({ 'text' }, n.buf_lines(0))
    end
  end)

  it('finds out that a symbolic link leads to a file which is open', function()
    t.skip(t.is_os('win'), 'N/A: creating symbolic links needs privileges')
    local path, link = new_file('text\n'), t.tmpname(false)
    assert(vim.uv.fs_symlink(path, link))
    open(path)
    expect_error('^it is already open$', link)
  end)

  for name, link in pairs({ ['symbolic'] = 'fs_symlink', ['hard'] = 'fs_link' }) do
    it(
      ('opens a file which the remote has open under the name of a %s link'):format(name),
      function()
        t.skip(t.is_os('win'), 'N/A: creating symbolic links needs privileges')
        local path, other = new_file('one\n'), t.tmpname(false)
        assert(vim.uv[link](path, other))
        on_remote(function(p)
          vim.cmd.edit(p)
          vim.cmd.enew()
        end, other)
        t.write_file(path, 'two\n', true) -- So it is also loaded again.
        open(path)
        eq({ 'two' }, n.buf_lines(0))
        feed('A!<Esc>')
        command('write')
        eq('two!\n', (t.read_file(path)))
      end
    )
  end

  it('opens a file which has a swap file, without a question on the remote', function()
    local path = new_file('\233\n') -- Latin1: an error while reading it is not ignored.
    local swapdir = t.tmpname(false)
    n.mkdir_p(swapdir)
    local enable_swapfile = ('set swapfile directory=%s//'):format(swapdir)
    local other = n.new_session(true)
    other:request('nvim_command', enable_swapfile)
    other:request('nvim_command', ('edit %s | preserve'):format(path))
    eq(1, #n.fn.readdir(swapdir))

    remote:request('nvim_command', enable_swapfile)
    remote:request('nvim_ui_attach', 80, 24, { rgb = true }) -- Without a UI nothing is asked.
    local function shortmess()
      return vim.go.shortmess
    end
    local before = on_remote(shortmess)
    open(path)
    eq({ 'é' }, n.buf_lines(0))
    eq(before, on_remote(shortmess))
    other:close()
  end)

  it('fills each buffer with its own file if an autocommand opens another remote name', function()
    local first, second = new_file('one\n'), new_file('two\n')
    local other = n.exec_lua(function(a, p)
      require('nvim.remotesync')
      return ('remotesync://%s/%s'):format(vim.uri.encode(a, 'rfc2396'), p)
    end, addr, second)
    command('edit Xfirst')
    command('autocmd BufLeave Xfirst ++once ++nested split ' .. n.fn.fnameescape(other))
    local buf = open(first)
    eq({ { 'one' }, { 'two' } }, { n.buf_lines(buf), n.buf_lines(n.fn.bufnr(other)) })
  end)

  it('takes no local buffer number from the answer of the remote', function()
    set_answer('return { id = "x", path = "/f", text = "text", modified = false, buf = 1 }')
    command('set eventignore=all')
    local buf = open('')
    eq(api.nvim_get_current_buf(), buf)
    eq({ 'text' }, n.buf_lines(0))
  end)

  for name, case in pairs({
    ['from an autocommand without "nested"'] = { '', 'lua' },
    ['while \'eventignore\' is "all"'] = { '++nested set eventignore=all |', '' },
  }) do
    it('works ' .. name, function()
      command('filetype on | edit Xfirst')
      local path = new_file('text\n', '.lua')
      local call = ('lua require("nvim.remotesync").open(%q, %q)'):format(addr, path)
      command(('autocmd User Open ++once %s %s'):format(case[1], call))
      command('doautocmd User Open')
      command('set eventignore=')
      eq({ addr, path }, { name_parts() })
      eq({ 'text' }, n.buf_lines(0))
      eq(case[2], api.nvim_get_option_value('filetype', {}))
      feed('A!<Esc>')
      command('write')
      eq('text!\n', (t.read_file(path)))
    end)
  end

  it('shows the error of a FileType autocommand, also from one without "nested"', function()
    command('filetype on | autocmd FileType lua throw "boom"')
    local path = new_file('text\n', '.lua')
    local call = ('lua require("nvim.remotesync").open(%q, %q)'):format(addr, path)
    command('autocmd User Open ++once ' .. call)
    matches('boom', t.pcall_err(command, 'doautocmd User Open'))
    eq({ 'text' }, n.buf_lines(0))
    feed('A!<Esc>')
    command('write')
    eq('text!\n', (t.read_file(path)))
  end)

  it('never waits for a key, also from an autocommand without "nested"', function()
    Screen.new(20, 5)
    command('set shortmess=')
    local call = ('lua require("nvim.remotesync").open(%q, %q)'):format(addr, new_file('text\n'))
    command('autocmd User Open ++once ' .. call)
    feed(':doautocmd User Open<CR>')
    eq({ 'text' }, n.buf_lines(0))
    eq('n', api.nvim_get_mode().mode) -- It is "r" while waiting for <Enter>.
  end)

  it('keeps window options which a FileType autocommand sets', function()
    command('filetype on | edit Xfirst | autocmd FileType lua setlocal foldcolumn=3')
    open(new_file('text\n', '.lua'))
    eq('3', api.nvim_get_option_value('foldcolumn', {}))
  end)

  it('can open another file from a FileType autocommand', function()
    command('filetype on')
    local first, second = new_file('one\n', '.lua'), new_file('two\n', '.txt')
    n.exec_lua(function(a, p)
      vim.api.nvim_create_autocmd('FileType', {
        pattern = 'lua',
        once = true,
        nested = true,
        callback = function()
          _G.other = require('nvim.remotesync').open(a, p)
        end,
      })
    end, addr, second)
    local buf = open(first)
    local other = n.exec_lua('return _G.other')
    eq({ { 'one' }, { 'two' } }, { n.buf_lines(buf), n.buf_lines(other) })
  end)

  it('makes the previous buffer the alternate file, also if it had \'bufhidden\' "wipe"', function()
    command('edit Xfirst')
    local first = api.nvim_get_current_buf()
    open(new_file('text\n'))
    eq(first, n.fn.bufnr('#'))
    command('edit Xsecond | set bufhidden=wipe')
    local wiped = api.nvim_get_current_buf()
    open(new_file('text\n'))
    eq(false, api.nvim_buf_is_valid(wiped))
  end)

  it('gives the reason if the question about unsaved changes is cancelled', function()
    local screen = Screen.new(80, 10)
    command('set confirm nohidden | call setline(1, "mine")')
    local path = new_file('text\n')
    local before = state()
    n.exec_lua(function(a, p)
      vim.keymap.set('n', 'x', function()
        _G.result = { pcall(require('nvim.remotesync').open, a, p) }
      end)
    end, addr, path)
    feed('x')
    screen:expect({ any = 'Save changes' })
    feed('c')
    local ok, err = unpack(n.exec_lua('return _G.result'))
    eq(false, ok)
    matches(': :edit did not read the file$', err)
    retry(nil, nil, function()
      eq(before, state())
    end)
  end)

  describe('fails, and changes nothing,', function()
    before_each(function()
      command('split | enew | call setline(1, "mine")')
    end)

    it('if nothing listens at the address', function()
      expect_error('^connection failed', '/f', n.new_pipename())
    end)

    it('if the connection is lost', function()
      set_answer('vim.cmd("qall!")')
      expect_error('.', '/f') -- The text depends on the system.
    end)

    it('if the remote does not answer in time', function()
      n.exec_lua(function()
        require('nvim.remotesync')._timeout = 100
      end)
      set_answer('vim.uv.sleep(300)')
      expect_error('^Request timed out after 100 ms', '/f')
    end)

    it('if the window may not show another buffer', function()
      command('set winfixbuf')
      expect_error('^E1513: ', new_file(''))
    end)

    it('if the current buffer has unsaved changes and cannot be hidden', function()
      command('set nohidden')
      local path = new_file('text\n')
      expect_error('E37: No write since last change', path)
      command('set hidden')
      open(path)
      eq({ 'text' }, n.buf_lines(0))
    end)

    it('if an autocommand fails on leaving the current buffer', function()
      command('autocmd BufLeave * throw "boom"')
      expect_error('boom', new_file(''))
    end)

    it('keeping the buffer which :bdelete left', function()
      local path = new_file('')
      open(path)
      command('bdelete | call setline(1, "mine") | set nohidden')
      retry(nil, nil, function()
        eq({}, socket_chans()) -- Or expect_error() compares with a channel which is closing.
      end)
      expect_error('E37: No write since last change', path)
    end)

    it('while text is locked', function()
      set_file('/f', '')
      local before = state()
      n.exec_lua(function(a)
        vim.keymap.set('n', 'x', function()
          _G.result = { pcall(require('nvim.remotesync').open, a, '/f') }
          return ''
        end, { expr = true })
      end, addr)
      feed('x')
      local ok, err = unpack(n.exec_lua('return _G.result'))
      eq(false, ok)
      matches(': E565: Not allowed to change text or change window$', err)
      retry(nil, nil, function()
        eq(before, state())
      end)
    end)

    for name, path in pairs({
      ['a backtick'] = '/a`b',
      ['a newline'] = '/a\nb',
      ['DEL'] = '/a\127b',
    }) do
      it('if the remote path contains ' .. name, function()
        set_file(path, '')
        expect_error('^not a valid path$', path)
      end)
    end

    it('for a directory', function()
      expect_error('^not a readable file$', vim.fs.dirname(new_file('')))
    end)

    it('for a named pipe', function()
      t.skip(t.is_os('win'), 'N/A: no named pipes in the file system')
      local path = t.tmpname(false)
      eq(0, os.execute('mkfifo ' .. path))
      expect_error('^not a readable file$', path)
    end)

    it('for a path below a file', function()
      t.skip(t.is_os('win'), 'N/A: Windows reports a missing file')
      expect_error('^not a readable file$', new_file('') .. '/file')
    end)

    it('for an unreadable file', function()
      t.skip(t.is_os('win'), 'N/A: file permissions are POSIX-only')
      t.skip(vim.uv.getuid() == 0, 'root ignores file permissions')
      local path = new_file('secret\n')
      assert(vim.uv.fs_chmod(path, 0))
      expect_error('^not a readable file$', path)
    end)

    it('for a URL, without running commands on the remote', function()
      local marker = t.tmpname(false)
      expect_error('^not a readable file$', 'term://touch ' .. marker)
      eq(nil, vim.uv.fs_stat(marker))
    end)

    it('each time an autocommand fails while loading on the remote', function()
      local path = new_file('text\n')
      on_remote(function(p)
        vim.cmd.badd(p)
      end, path)
      open(path)
      command('bwipeout')
      retry(nil, nil, function()
        eq({}, socket_chans()) -- Or expect_error() compares with a channel which is closing.
      end)
      on_remote(function(p)
        vim.cmd.bunload(vim.fn.bufnr(p))
        vim.cmd('autocmd BufReadPost * call setline(1, "half done") | throw "boom"')
      end, path)
      expect_error('^BufReadPost Autocommands for "%*": boom$', path)
      expect_error('^BufReadPost Autocommands for "%*": boom$', path)
      local listed = on_remote(function(p)
        return vim.fn.buflisted(p)
      end, path)
      eq(1, listed) -- The remote keeps it in its buffer list.
    end)

    for _, cmd in ipairs({ 'bunload!', 'bdelete!', 'bwipeout!', 'file Xother' }) do
      it(('if an autocommand on the remote runs :%s after reading'):format(cmd), function()
        local path = new_file('one\n')
        on_remote(function(p, c)
          vim.cmd.edit(p)
          vim.cmd.new() -- Nvim refuses to unload the only buffer.
          vim.cmd('autocmd BufReadPost * ' .. c)
        end, path, cmd)
        t.write_file(path, 'two\n', true)
        expect_error('^an autocommand on the remote closed or renamed the buffer$', path)
        eq('two\n', (t.read_file(path)))
      end)
    end

    for name, answer in pairs({
      ['a number'] = '5',
      ['an id of the wrong type'] = '{ id = 1, path = "/f", text = "", modified = false }',
      ['a path of the wrong type'] = '{ id = "x", path = {}, text = "", modified = false }',
      ['a text of the wrong type'] = '{ id = "x", path = "/f", text = { "x" }, modified = false }',
      ["'modified' of the wrong type"] = '{ id = "x", path = "/f", text = "", modified = "x" }',
    }) do
      it('if the remote answers with ' .. name, function()
        set_answer('return ' .. answer)
        expect_error('^malformed answer from the remote$', '/f')
      end)
    end

    it('with one short line if the remote sends a long error', function()
      set_answer('error("boom\\n" .. ("x"):rep(1e6), 0)')
      expect_error('^boom$', '/f')
      set_answer('error(("x"):rep(1e6), 0)')
      expect_error('^' .. ('x'):rep(995) .. '$', '/f') -- 1000 bytes with "Lua: ".
    end)
  end)
end)
