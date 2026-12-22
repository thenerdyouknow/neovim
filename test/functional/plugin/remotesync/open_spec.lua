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
    -- An error in a callback shows up only here.
    local errmsg = api.nvim_get_vvar('errmsg')
    env:stop()
    eq('', errmsg)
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

  local function state()
    return { bufs = api.nvim_list_bufs(), buf = api.nvim_get_current_buf() }
  end

  --- @return integer
  local function remote_chan_count()
    return env:on_remote(function()
      return #api.nvim_list_chans()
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

  local function calls()
    return n.exec_lua('return _G.calls')
  end

  --- Checks that open() fails with one error matching `pattern`, and leaves nothing behind.
  ---
  --- @param pattern string
  --- @param path string
  --- @param addr? string
  local function expect_error(pattern, path, addr)
    local before = state()
    local chans = remote_chan_count()
    start_open(path, addr)
    retry(nil, nil, function()
      neq({}, calls())
      eq(chans, remote_chan_count())
    end)
    eq(1, #calls())
    eq(nil, calls()[1].buf)
    t.matches(pattern, calls()[1].err)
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
              _G.fake_closed = true
            end
          end)
        end)
      end, addr, reply)
    end)
    return addr
  end

  local function expect_fake_closed()
    retry(nil, nil, function()
      eq(
        true,
        env:on_remote(function()
          return n.exec_lua('return _G.fake_closed')
        end)
      )
    end)
  end

  --- @param response any
  --- @return string
  local function encode_response(response)
    return vim.mpack.encode({ 1, 1, vim.NIL, response })
  end

  for name, case in pairs({
    text = { 'hello\n\n\tindented  \nlast\n', { 'hello', '', '\tindented  ', 'last' } },
    ['an empty file'] = { '', { '' } },
    ['multibyte text'] = {
      'héllo wörld\n日本語 🎉👨‍👩‍👧\n',
      { 'héllo wörld', '日本語 🎉👨‍👩‍👧' },
    },
    ['a NUL byte'] = { 'a\0b\n', { 'a\0b' } },
  }) do
    it('shows exactly ' .. name, function()
      local path = new_file(case[1])
      command('set swapfile')
      local buf = env:open(path)
      eq(buf, api.nvim_get_current_buf())
      eq('remotesync://' .. path, api.nvim_buf_get_name(0))
      eq('acwrite', option('buftype'))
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

  it('resolves a relative path on the remote', function()
    local path = new_file('relative\n')
    env:on_remote(function()
      api.nvim_set_current_dir(vim.fs.dirname(path))
    end)
    env:open(vim.fs.basename(path))
    eq('remotesync://' .. path, api.nvim_buf_get_name(0))
    eq({ 'relative' }, env:local_lines())
  end)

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
    retry(nil, nil, function()
      eq({ { buf = api.nvim_win_get_buf(win) } }, calls())
    end)
    eq(other_win, api.nvim_get_current_win())
    eq(other_buf, api.nvim_get_current_buf())
  end)

  it('calls the callback once and closes the connection', function()
    local chans = remote_chan_count()
    start_open(new_file('text\n'))
    retry(nil, nil, function()
      neq({}, calls())
      eq(chans, remote_chan_count())
    end)
    eq({ { buf = api.nvim_get_current_buf() } }, calls())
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
    local function edit_with_swapfile()
      api.nvim_set_option_value('directory', swapdir .. '//', {})
      api.nvim_set_option_value('swapfile', true, {})
      command('edit ' .. path)
      command('preserve')
      return n.fn.swapname('')
    end

    local other = n.new_session(true)
    local swapfile = env:on(other, edit_with_swapfile)
    ok(vim.uv.fs_stat(swapfile) ~= nil, 'a swap file', swapfile)

    env:on_remote(function()
      api.nvim_set_option_value('directory', swapdir .. '//', {})
      api.nvim_set_option_value('swapfile', true, {})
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
      local path = new_file('')
      env:on_remote(function()
        n.exec_lua(function()
          vim.api.nvim_create_autocmd('BufReadPost', {
            callback = function()
              _G.loading = true
              vim.wait(10000, function()
                return _G.go_on
              end)
            end,
          })
        end)
      end)
      local before = state()
      start_open(path)
      retry(nil, nil, function()
        env:on_remote(function()
          eq(true, n.exec_lua('return _G.loading'))
        end)
      end)
      eq({}, calls())

      env:cut_link()
      retry(nil, nil, function()
        eq({ { err = 'connection closed' } }, calls())
      end)
      eq(before, state())
      env:on_remote(function()
        n.exec_lua('_G.go_on = true')
      end)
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

    it('for a folder', function()
      expect_error(' is not a file$', vim.fs.dirname(new_file('')))
    end)

    it('for a URL, without running commands on the remote', function()
      local marker = t.tmpname(false)
      expect_error(' is not a file$', 'term://touch ' .. marker)
      eq(nil, vim.uv.fs_stat(marker))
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

    it('if an autocommand of the remote fails while loading', function()
      env:on_remote(function()
        command('autocmd BufReadPost * throw "boom"')
      end)
      expect_error('^BufReadPost Autocommands for "%*": boom$', new_file('text\n'))
    end)

    it('if the window may not show another buffer', function()
      command('set winfixbuf')
      expect_error('^E1513: ', new_file('text\n'))
    end)

    it('if an autocommand deletes the buffer', function()
      command('autocmd BufWinEnter remotesync://* bwipeout!')
      expect_error('^Invalid buffer id', new_file('text\n'))
    end)
  end)

  describe('is safe from a hostile remote', function()
    local function file(changes)
      local valid = { path = '/f', lines = { 'text' }, filetype = '', modified = false }
      return { result = vim.tbl_extend('force', valid, changes) }
    end

    it('(the fake remote works)', function()
      start_open('/f', start_fake_remote(encode_response(file({}))))
      retry(nil, nil, function()
        eq({ { buf = api.nvim_get_current_buf() } }, calls())
      end)
      eq({ 'text' }, env:local_lines())
    end)

    local function expect_rejected(pattern, reply)
      expect_error(pattern, '/f', start_fake_remote(reply))
      expect_fake_closed()
    end

    for name, case in pairs({
      ['bytes which are not msgpack'] = { '^invalid data from the remote: ', '\193' },
      ['a message which is not a list'] = { '^malformed message', vim.mpack.encode(5) },
      ['an invalid filetype'] = { '^E474: ', encode_response(file({ filetype = '../x|quit' })) },
    }) do
      it('which sends ' .. name, function()
        expect_rejected(unpack(case))
      end)
    end

    for name, response in pairs({
      ['an error which is a string'] = { 1, 1, 'boom', vim.NIL },
      ['an error without a text'] = { 1, 1, { 0 }, vim.NIL },
      ['no result'] = { 1, 1 },
      ['a result of the wrong type'] = { 1, 1, vim.NIL, 5 },
      ['an error text of the wrong type'] = { 1, 1, vim.NIL, { err = { 'boom' } } },
    }) do
      it('which responds with ' .. name, function()
        expect_rejected('^malformed response', vim.mpack.encode(response))
      end)
    end

    for name, changes in pairs({
      ['a path of the wrong type'] = { path = { 'x' } },
      ['a path with a NUL byte'] = { path = '/a\0b' },
      ['a filetype of the wrong type'] = { filetype = 5 },
      ["'modified' of the wrong type"] = { modified = 'x' },
      ['lines of the wrong type'] = { lines = 'x' },
      ['no lines'] = { lines = {} },
      ['a line of the wrong type'] = { lines = { 1 } },
      ['a line with a line break'] = { lines = { 'a\nb' } },
    }) do
      it('which sends a file with ' .. name, function()
        expect_rejected('^malformed file', encode_response(file(changes)))
      end)
    end

    it('which sends no file', function()
      expect_rejected('^malformed file', encode_response({ other = 1 }))
    end)

    it('which never stops sending', function()
      local addr = start_fake_remote('')
      start_open('/f', addr)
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
      eq({}, calls())
      local memory = n.exec_lua('return vim.uv.resident_set_memory()')
      ok(memory < 200e6, 'less than 200 MB in use', memory)
    end)

    it('which sends commands', function()
      local reply = vim
        .iter({
          { 0, 1, 'nvim_exec_lua', { 'vim.g.pwned = 1', {} } },
          { 0, 1, 'nvim_command', { 'let g:pwned = 2' } },
          { 2, 'nvim_exec_lua', { 'vim.g.pwned = 3', {} } },
          { 2, 'nvim_command', { 'let g:pwned = 4' } },
          { 1, 1, vim.NIL, file({}) },
        })
        :map(vim.mpack.encode)
        :join('')
      start_open('/f', start_fake_remote(reply))
      -- The response comes last, so everything before it was handled.
      retry(nil, nil, function()
        eq({ { buf = api.nvim_get_current_buf() } }, calls())
      end)
      eq(0, n.fn.exists('g:pwned'))
    end)
  end)
end)
