-- Tests for require('nvim.remotesync').open(), with a second Nvim as the remote.

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local exec_lua_in = require('test.functional.testnvim.exec_lua')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, neq, matches, retry = t.eq, t.neq, t.matches, t.retry
local api, command, feed = n.api, n.command, n.feed

describe('remotesync open()', function()
  local remote --- @type test.Session
  local addr --- @type string

  before_each(function()
    n.clear()
    addr = n.new_pipename()
    remote = n.new_session(true, { args = { '--listen', addr } })
    eq(true, (remote:request('nvim_eval', '1'))) -- Wait until it listens.
  end)

  after_each(function()
    remote:close()
  end)

  --- Like `n.exec_lua()`, which runs code in the local Nvim.
  local function on_remote(fn, ...)
    return exec_lua_in(remote, 2, fn, ...)
  end

  --- @param text string
  --- @param ext? string
  --- @return string path
  local function new_file(text, ext)
    local path = t.tmpname(false) .. (ext or '')
    t.write_file(path, text, true)
    return path
  end

  --- @param path string
  --- @return integer buf
  local function open(path)
    return n.exec_lua(function(a, p)
      return require('nvim.remotesync').open(a, p)
    end, addr, path)
  end

  --- Gets open socket channel IDs.
  ---
  --- @return integer[]
  local function socket_chans()
    local ids = {} --- @type integer[]
    for _, chan in ipairs(api.nvim_list_chans()) do
      if chan.stream == 'socket' then
        table.insert(ids, chan.id)
      end
    end
    table.sort(ids)
    return ids
  end

  --- Gets what a failed open() must leave as it was.
  local function state()
    return n.exec_lua(function()
      return {
        bufs = vim.api.nvim_list_bufs(),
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
    local before_chans = socket_chans()
    local ok, err = n.exec_lua(function(a, p)
      return pcall(require('nvim.remotesync').open, a, p)
    end, server, path)
    eq(false, ok)
    local prefix = ('cannot open %s on %s: '):format(path, server)
    eq(prefix, err:sub(1, #prefix))
    matches(pattern, err:sub(#prefix + 1))
    retry(nil, nil, function()
      eq(before_chans, socket_chans())
    end)
    eq(before, state())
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
      set_answer(('return { id = 1, path = %q, text = "", modified = false }'):format(path))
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

  it('never leaves a named buffer without its text if a local autocommand fails', function()
    command('autocmd BufFilePost * throw "boom"')
    matches('boom', t.pcall_err(open, new_file('text\n')))
    eq({ 'text' }, n.buf_lines(0))
  end)

  it('takes special characters in a path literally', function()
    local path = new_file('text\n', ' %[1] {a,b} $HOME ~ #')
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
      set_answer(
        ('return { id = 1, path = %q, text = %q, modified = false }'):format(case[1], case[2])
      )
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

  for name, cmd in pairs({ ['a named'] = 'edit Xmine', ['an unnamed'] = 'enew' }) do
    it(('never overwrites %s buffer to which an autocommand switches'):format(name), function()
      command(cmd .. ' | call setline(1, "mine")')
      local mine = api.nvim_get_current_buf()
      command(('autocmd BufEnter * buffer %d'):format(mine))
      matches('an autocommand switched to another buffer$', t.pcall_err(open, new_file('text\n')))
      eq({ 'mine' }, n.buf_lines(mine))
      eq(true, api.nvim_get_option_value('modified', { buf = mine }))
    end)
  end

  it('does not take over an empty named buffer to which an autocommand switches', function()
    command('edit Xmine')
    local mine = api.nvim_get_current_buf()
    command(('autocmd BufEnter * buffer %d'):format(mine))
    matches('an autocommand switched to another buffer$', t.pcall_err(open, new_file('text\n')))
    eq({ '' }, n.buf_lines(mine))
  end)

  it('does not take over an emptied unnamed buffer to which an autocommand switches', function()
    command('enew')
    feed('imine<Esc>dd')
    local mine = api.nvim_get_current_buf()
    command(('autocmd BufEnter * buffer %d'):format(mine))
    matches('an autocommand switched to another buffer$', t.pcall_err(open, new_file('text\n')))
    eq({ '' }, n.buf_lines(mine))
    feed('u')
    eq({ 'mine' }, n.buf_lines(mine))
  end)

  it('opens a file again only after its buffer was unloaded', function()
    local path = new_file('text\n')
    local buf = open(path)
    expect_error('^it is already open$', path)
    for _, cmd in ipairs({ 'bdelete! ', 'bwipeout! ' }) do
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

  it('opens a file which has a swap file, without a question on the remote', function()
    local path = new_file('text\n')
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
    eq({ 'text' }, n.buf_lines(0))
    eq(before, on_remote(shortmess))
    other:close()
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

    it('while text is locked', function()
      set_answer('return { id = 1, path = "/f", text = "", modified = false }')
      local before = state()
      local before_chans = socket_chans()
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
        eq(before_chans, socket_chans())
      end)
      eq(before, state())
    end)

    for name, path in pairs({ ['a backtick'] = '/a`b', ['a newline'] = '/a\nb' }) do
      it('if the remote path contains ' .. name, function()
        set_answer(('return { id = 1, path = %q, text = "", modified = false }'):format(path))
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
        vim.cmd('autocmd BufReadPost * call setline(1, "half done") | throw "boom"')
      end, path)
      expect_error('^BufReadPost Autocommands for "%*": boom$', path)
      expect_error('^BufReadPost Autocommands for "%*": boom$', path)
      local listed = on_remote(function(p)
        return vim.fn.buflisted(p)
      end, path)
      eq(1, listed) -- The remote keeps it in its buffer list.
    end)

    for name, answer in pairs({
      ['a number'] = '5',
      ['an id of the wrong type'] = '{ id = "x", path = "/f", text = "", modified = false }',
      ['a path of the wrong type'] = '{ id = 1, path = {}, text = "", modified = false }',
      ['a text of the wrong type'] = '{ id = 1, path = "/f", text = { "x" }, modified = false }',
      ["'modified' of the wrong type"] = '{ id = 1, path = "/f", text = "", modified = "x" }',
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

  it('fails and closes the connection if an autocommand unloads the new buffer', function()
    command('edit Xother')
    local path = new_file('text\n')
    command('autocmd BufFilePost * bunload!')
    local ok, err = n.exec_lua(function(a, p)
      return pcall(require('nvim.remotesync').open, a, p)
    end, addr, path)
    eq(false, ok)
    local prefix = ('cannot open %s on %s: '):format(path, addr)
    eq(prefix, err:sub(1, #prefix))
    matches('^buffer was unloaded$', err:sub(#prefix + 1))
    retry(nil, nil, function()
      eq({}, socket_chans())
    end)
  end)

  it('rejects API calls from the remote', function()
    set_answer([[
      for _, chan in ipairs(vim.api.nvim_list_chans()) do
        if chan.mode == 'rpc' and chan.stream == 'socket' then
          local _, err = pcall(vim.rpcrequest, chan.id, 'nvim_command', 'let g:pwned = 1')
          return { id = 1, path = '/f', text = err, modified = false }
        end
      end
    ]])
    open('/f')
    eq({ 'Rejected API call from untrusted peer: nvim_command' }, n.buf_lines(0))
    eq(0, n.fn.exists('g:pwned'))
  end)
end)
