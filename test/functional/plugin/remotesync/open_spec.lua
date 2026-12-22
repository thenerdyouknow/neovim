-- Opening a remote file with require('nvim.remotesync').open().

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local util = require('test.functional.plugin.remotesync.testutil')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, neq, ok, retry = t.eq, t.neq, t.ok, t.retry
local api, command, feed = n.api, n.command, n.feed

describe('remotesync open', function()
  local env --- @type test.remotesync.Env

  before_each(function()
    env = util.start()
  end)

  after_each(function()
    -- An error in a callback shows up only here. Fails if the local Nvim has crashed.
    local alive, errmsg = pcall(api.nvim_get_vvar, 'errmsg')
    env:stop()
    eq({ true, '' }, { alive, errmsg })
  end)

  --- @param text string
  --- @param ext? string
  --- @return string path
  local function new_file(text, ext)
    local path = t.tmpname(false) .. (ext or '')
    t.write_file(path, text, true)
    return path
  end

  local function option(name)
    return api.nvim_get_option_value(name, {})
  end

  --- Gets what a failed open() must leave as it was.
  local function state()
    return n.exec_lua(function()
      local wins = {} --- @type { tab: integer, win: integer, buf: integer }[]
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        table.insert(wins, {
          tab = vim.api.nvim_win_get_tabpage(win),
          win = win,
          buf = vim.api.nvim_win_get_buf(win),
        })
      end
      local pipes = 0
      vim.uv.walk(function(handle)
        if handle:get_type() == 'pipe' and not handle:is_closing() then
          pipes = pipes + 1
        end
      end)
      return {
        bufs = vim.api.nvim_list_bufs(),
        wins = wins,
        win = vim.api.nvim_get_current_win(),
        pipes = pipes,
      }
    end)
  end

  --- Starts open() without waiting. Calls of the callback are collected in `_G.calls`.
  ---
  --- @param path string
  --- @param addr? string
  local function start_open(path, addr)
    n.exec_lua(function(a, p)
      _G.calls = {}
      require('nvim.remotesync').open(a, p, function(err, buf)
        table.insert(_G.calls, { err = err, buf = buf })
      end)
    end, addr or env.addr, path)
  end

  --- Waits until the callback was called, and returns the arguments of every call.
  ---
  --- @return { err: string?, buf: integer? }[]
  local function wait_for_calls()
    retry(nil, nil, function()
      neq({}, n.exec_lua('return _G.calls'))
    end)
    return n.exec_lua('return _G.calls')
  end

  --- Checks that open() fails with one error matching `pattern`, and leaves nothing behind.
  ---
  --- @param pattern string
  --- @param path string
  --- @param addr? string
  local function expect_error(pattern, path, addr)
    local before = state()
    start_open(path, addr)
    local calls = wait_for_calls()
    eq(1, #calls)
    eq(nil, calls[1].buf)
    t.matches(pattern, calls[1].err)
    eq(before, state())
  end

  --- Starts a fake remote, which answers the first message with `reply`.
  ---
  --- @param reply string
  --- @return string addr
  local function start_fake_remote(reply)
    local addr = n.new_pipename()
    env:on_remote(function()
      n.exec_lua(function(a, r)
        local server = assert(vim.uv.new_pipe())
        assert(server:bind(a))
        server:listen(1, function()
          local client = assert(vim.uv.new_pipe())
          server:accept(client)
          _G.fake_client = client
          client:read_start(function(_, data)
            if data then
              client:write(r)
            else
              client:close()
              server:close()
            end
          end)
        end)
      end, addr, reply)
    end)
    return addr
  end

  for name, case in pairs({
    text = { 'hello\n\n\tindented  \nlast\n', { 'hello', '', '\tindented  ', 'last' } },
    ['an empty file'] = { '', { '' } },
    ['multibyte text'] = {
      'héllo wörld\n日本語 🎉👨‍👩‍👧\n',
      { 'héllo wörld', '日本語 🎉👨‍👩‍👧' },
    },
    ['a NUL byte'] = { 'a\0b\n', { 'a\0b' } },
    ['text which arrives in many pieces'] = { ('x'):rep(1e6) .. '\n', { ('x'):rep(1e6) } },
  }) do
    it('shows exactly ' .. name, function()
      local path = new_file(case[1])
      command('set swapfile')
      local buf = env:open(path)
      eq(buf, api.nvim_get_current_buf())
      eq('remotesync://' .. path, api.nvim_buf_get_name(0))
      eq('acwrite', option('buftype'))
      eq(true, option('buflisted'))
      eq(false, option('swapfile'))
      eq(false, option('modified'))
      eq(case[2], env:local_lines())
    end)
  end

  it('keeps bytes which are not valid UTF-8', function()
    local path = new_file('')
    env:on_remote(function()
      command('edit ' .. path)
      api.nvim_buf_set_lines(0, 0, -1, true, { 'a \128 \195( \255\254' })
    end)
    env:open(path)
    eq({ 'a \128 \195( \255\254' }, env:local_lines())
  end)

  it("shows unsaved text of the remote and takes over 'modified'", function()
    local path = new_file('saved\n')
    env:on_remote(function()
      command('edit ' .. path)
      feed('ccunsaved<Esc>')
    end)
    env:open(path)
    eq({ 'unsaved' }, env:local_lines())
    eq(true, option('modified'))
  end)

  it('lets undo go back to the opened text, and no further', function()
    env:open(new_file('text\n'))
    feed('Amore<Esc>')
    eq({ 'textmore' }, env:local_lines())
    feed('u')
    eq({ 'text' }, env:local_lines())
    feed('u')
    eq({ 'text' }, env:local_lines())
  end)

  for name, prefix in pairs({ ['a relative path'] = '', ['`~`'] = '~/' }) do
    it('resolves ' .. name .. ' on the remote', function()
      local path = new_file('text\n')
      env:on_remote(function()
        api.nvim_set_current_dir(vim.fs.dirname(path))
        n.fn.setenv('HOME', vim.fs.dirname(path))
      end)
      env:open(prefix .. vim.fs.basename(path))
      eq('remotesync://' .. path, api.nvim_buf_get_name(0))
      eq({ 'text' }, env:local_lines())
    end)
  end

  it('gives an empty buffer for a missing file, without creating it', function()
    local path = t.tmpname(false)
    env:open(path)
    eq({ '' }, env:local_lines())
    eq(false, option('modified'))
    eq(nil, vim.uv.fs_stat(path))
  end)

  it("takes 'filetype' from the remote and applies local settings for it", function()
    command('filetype plugin indent on | syntax on')
    command('autocmd FileType python setlocal shiftwidth=7 nowrap')
    local path = new_file('x = 1\n', '.lua')
    env:on_remote(function()
      command('autocmd BufRead *.lua set filetype=python')
    end)

    env:open(path)
    eq('python', option('filetype'))
    eq('python', n.eval('b:current_syntax'))
    neq('', option('indentexpr'))
    eq(7, option('shiftwidth'))
    eq(false, option('wrap'))
    command('enew')
    eq(true, option('wrap'))
  end)

  it('uses the window which was current when it was called', function()
    local win = api.nvim_get_current_win()
    env:set_link({ frozen = true })
    start_open(new_file('text\n'))
    command('split | enew')
    local other_win, other_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
    env:set_link({ frozen = false })
    local calls = wait_for_calls()
    eq({ { buf = api.nvim_win_get_buf(win) } }, calls)
    eq(other_win, api.nvim_get_current_win())
    eq(other_buf, api.nvim_get_current_buf())
  end)

  it('calls the callback once and closes the connection', function()
    local pipes = state().pipes
    start_open(new_file('text\n'))
    local calls = wait_for_calls()
    eq({ { buf = api.nvim_get_current_buf() } }, calls)
    eq(pipes, state().pipes)
  end)

  it('refuses a file which is open already, but not one which was closed', function()
    local path = new_file('text\n')
    env:open(path)
    expect_error('^E95: ', path)
    for _, cmd in ipairs({ 'bdelete!', 'bwipeout!' }) do
      command(cmd)
      env:open(path)
      eq({ 'text' }, env:local_lines())
    end
  end)

  it('opens a file which has a swap file, without a prompt on the remote', function()
    local path = new_file('swapped\n')
    local swapdir = t.tmpname(false)
    n.mkdir_p(swapdir)
    local enable_swapfile = ('set swapfile directory=%s//'):format(swapdir)

    local other = n.new_session(true)
    local swapfile = env:on(other, function()
      command(enable_swapfile)
      command('edit ' .. path)
      command('preserve')
      return n.fn.swapname('')
    end)
    ok(vim.uv.fs_stat(swapfile) ~= nil, 'a swap file', swapfile)

    env:on_remote(function()
      command(enable_swapfile)
      -- With a UI, a message about the swap file would wait for a key.
      api.nvim_ui_attach(80, 24, { rgb = true })
    end)
    env:open(path)
    eq({ 'swapped' }, env:local_lines())
    env:on_remote(function()
      eq({ blocking = false, mode = 'n' }, api.nvim_get_mode())
    end)
    other:close()
  end)

  describe('fails', function()
    it('if nothing listens at the address', function()
      expect_error('^cannot connect to ', new_file(''), n.new_pipename())
    end)

    it('if the connection is refused', function()
      env:set_link({ refuse = true })
      expect_error('^connection closed$', new_file(''))
    end)

    it('if the connection is cut before the answer', function()
      local before = state()
      env:set_link({ frozen = true })
      start_open(new_file(''))
      retry(nil, nil, function()
        eq(1, env:held())
      end)
      env:cut_link()
      eq({ { err = 'connection closed' } }, wait_for_calls())
      eq(before, state())
    end)

    it('if the remote is too old to have this module', function()
      env:on_remote(function()
        command('set runtimepath=')
      end)
      expect_error("^module 'nvim.remotesync' not found:$", new_file(''))
    end)

    it('with one message if there is no callback', function()
      env:set_link({ refuse = true })
      n.exec_lua(function(addr)
        require('nvim.remotesync').open(addr, 'file')
      end, env.addr)
      env:expect_message('^remotesync: connection closed$')
    end)

    it('for a directory', function()
      expect_error(' is not a file$', vim.fs.dirname(new_file('')))
    end)

    it('for a file which is larger than a message may be', function()
      local path = new_file(('x'):rep(17 * 1024 * 1024))
      expect_error('^file too large: the remote sent more than 16 MB$', path)
    end)

    it('for a URL, without running commands on the remote', function()
      local marker = t.tmpname(false)
      expect_error(' is not a file$', 'term://touch ' .. marker)
      eq(nil, vim.uv.fs_stat(marker))
      expect_error(' is not a file$', 'https://neovim.io')
    end)

    it('for a path below a file', function()
      expect_error('^ENOTDIR: ', new_file('') .. '/file')
    end)

    it('for an unreadable file', function()
      t.skip(vim.uv.getuid() == 0, 'root ignores file permissions')
      local path = new_file('secret\n')
      assert(vim.uv.fs_chmod(path, 0))
      expect_error(' is not readable$', path)
    end)

    it('if an autocommand of the remote fails while loading, but not forever', function()
      local path = new_file('text\n')
      env:on_remote(function()
        command('autocmd BufReadPost * throw "boom"')
      end)
      for _ = 1, 2 do
        expect_error('^BufReadPost Autocommands for "%*": boom$', path)
      end
      env:on_remote(function()
        command('autocmd! BufReadPost')
      end)
      env:open(path)
      eq({ 'text' }, env:local_lines())
    end)

    -- In the local Nvim.
    local boom = 'autocmd BufWinEnter remotesync://* throw "boom"'
    for name, case in pairs({
      ['the window may not show another buffer'] = { 'set winfixbuf', '^E1513: ' },
      ['new buffers are not modifiable'] = {
        'set nomodifiable',
        "^Buffer is not 'modifiable'$",
      },
      ['an autocommand deletes the buffer when it is shown'] = {
        'autocmd BufWinEnter remotesync://* bwipeout!',
        '^Invalid buffer id',
      },
      ["an autocommand deletes the buffer when 'filetype' is set"] = {
        'autocmd FileType * bwipeout!',
        '^an autocommand deleted the buffer$',
      },
      ['an autocommand fails'] = { 'split\nautocmd BufEnter * throw "boom"', ': boom$' },
      ["an autocommand sets 'winfixbuf' and another one fails"] = {
        'split | autocmd BufWinEnter remotesync://* setlocal winfixbuf\n' .. boom,
        ': boom$',
      },
    }) do
      it('if ' .. name, function()
        n.exec(case[1])
        expect_error(case[2], new_file('text\n', '.lua'))
      end)
    end

    for name, cmd in pairs({
      ['prevents a new buffer'] = 'autocmd BufNew * throw "boom"',
      ['closes the window and fails'] = 'split | autocmd BufWinEnter * close | throw "boom"',
    }) do
      it('if an autocommand ' .. name, function()
        n.exec(cmd)
        start_open(new_file('text\n'))
        t.matches(': boom$', wait_for_calls()[1].err)
      end)
    end

    it('without closing the window if its old buffer is gone', function()
      command('split | enew | setlocal bufhidden=wipe')
      command(boom)
      local wins = api.nvim_list_wins()
      start_open(new_file('text\n'))
      t.matches(': boom$', wait_for_calls()[1].err)
      eq(wins, api.nvim_list_wins())
      eq('', api.nvim_buf_get_name(0))
    end)

    for name, case in pairs({
      ['opened a tab page'] = { 'tabnew', ': boom$' },
      ['closed the window'] = { 'new | only', '^the window was closed$' },
    }) do
      it('without touching other windows if the user has ' .. name, function()
        command(boom)
        env:set_link({ frozen = true })
        start_open(new_file('text\n'))
        command(case[1])
        local wins, bufs = state().wins, state().bufs
        env:set_link({ frozen = false })
        t.matches(case[2], wait_for_calls()[1].err)
        eq({ wins, bufs }, { state().wins, state().bufs })
      end)
    end
  end)

  describe('is safe from a hostile remote', function()
    before_each(function()
      command('split')
    end)

    local function file(changes)
      local valid = { path = '/f', lines = { 'text' }, filetype = '', modified = false }
      return vim.tbl_extend('force', valid, changes)
    end

    --- @param ... any
    --- @return string
    local function encode(...)
      return vim.iter({ ... }):map(vim.mpack.encode):join('')
    end

    local valid_response = encode({ 1, 1, vim.NIL, file({}) })
    local long_text = ('x'):rep(1000)

    for name, case in pairs({
      ['bytes which are not msgpack'] = { '^invalid data from the remote: ', '\193' },
      ['a message which is not a list'] = { '^malformed message', encode(5) .. valid_response },
      ['an error which is a string'] = {
        '^malformed response',
        encode({ 1, 1, 'boom', vim.NIL }),
      },
      ['an error without a text'] = { '^malformed response', encode({ 1, 1, { 0 }, vim.NIL }) },
      ['a response without a result'] = { '^malformed response', encode({ 1, 1 }) },
      -- Only the part which is shown may be searched: that is slow for some texts.
      ['a long error'] = {
        '^' .. long_text .. '$',
        encode({ 1, 1, { 0, long_text .. 'Vim(edit): boom' }, vim.NIL }),
      },
    }) do
      it('which sends ' .. name, function()
        expect_error(case[1], '/f', start_fake_remote(case[2]))
      end)
    end

    for name, result in pairs({
      ['of the wrong type'] = 5,
      ['with a path of the wrong type'] = file({ path = { 'x' } }),
      ['with a NUL byte in the path'] = file({ path = '/a\0b' }),
      ['with a filetype of the wrong type'] = file({ filetype = 5 }),
      ["with 'modified' of the wrong type"] = file({ modified = 'x' }),
      ['with lines of the wrong type'] = file({ lines = 'x' }),
      ['with lines which are not a list'] = file({ lines = { 'x', a = 'y' } }),
      ['without lines'] = file({ lines = {} }),
      ['with a line of the wrong type'] = file({ lines = { 1 } }),
      ['with a line break in a line'] = file({ lines = { 'a\nb' } }),
    }) do
      it('which sends a file ' .. name, function()
        local addr = start_fake_remote(encode({ 1, 1, vim.NIL, result }))
        expect_error('^malformed file', '/f', addr)
      end)
    end

    it('which sends an invalid filetype', function()
      command('set nohidden')
      local result = file({ filetype = '../x|quit', modified = true })
      expect_error('^E474: ', '/f', start_fake_remote(encode({ 1, 1, vim.NIL, result })))
    end)

    it('which never stops sending', function()
      start_open('/f', start_fake_remote(''))
      env:on_remote(function()
        n.exec_lua(function()
          local chunk = vim.mpack.encode({ 2, 'unknown', {} }):rep(10000)
          local function send()
            _G.fake_client:write(chunk, function(err)
              if not err then
                send()
              end
            end)
          end
          vim.wait(5000, function()
            return _G.fake_client ~= nil
          end)
          send()
        end)
      end)

      for _ = 1, 100 do
        feed('ix<Esc>')
        n.poke_eventloop()
      end
      eq({ ('x'):rep(100) }, env:local_lines())
      local growth = n.exec_lua(function()
        local before = vim.uv.resident_set_memory()
        -- Runs no scheduled callback, so nothing which is read meanwhile can be handled.
        vim.wait(1000, nil, nil, true)
        return vim.uv.resident_set_memory() - before
      end)
      ok(growth < 10e6, 'less than 10 MB more in use', growth)
      eq({}, n.exec_lua('return _G.calls'))
    end)

    for name, case in pairs({
      ['sends commands'] = {
        encode(
          { 0, 1, 'nvim_exec_lua', { 'vim.g.pwned = 1', {} } },
          { 0, 1, 'nvim_command', { 'let g:pwned = 2' } },
          { 2, 'nvim_exec_lua', { 'vim.g.pwned = 3', {} } },
          { 2, 'nvim_command', { 'let g:pwned = 4' } }
        ),
        '',
      },
      ['answers a request which was not sent'] = {
        encode({ 1, 2, vim.NIL, file({ lines = { 'wrong' } }) }),
        '',
      },
      ['sends more than one message may have, in several'] = {
        encode({ 2, ('x'):rep(9 * 1024 * 1024) }):rep(2),
        '',
      },
      ['sends invalid bytes after the answer'] = { '', '\193' },
    }) do
      it('which ' .. name .. ', and still opens its file', function()
        start_open('/f', start_fake_remote(case[1] .. valid_response .. case[2]))
        local calls = wait_for_calls()
        eq({ { buf = api.nvim_get_current_buf() } }, calls)
        eq({ 'text' }, env:local_lines())
        eq(0, n.fn.exists('g:pwned'))
      end)
    end
  end)
end)
