-- Tests for sending local edits to the remote with require('nvim.remotesync').

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local exec_lua_in = require('test.functional.testnvim.exec_lua')
local remotesync = require('test.functional.plugin.remotesync.testutil')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, matches, ok, retry = t.eq, t.matches, t.ok, t.retry
local api, command, feed = n.api, n.command, n.feed
local new_file, on_remote, open = remotesync.new_file, remotesync.on_remote, remotesync.open
local on_remote_buf, remote_tick = remotesync.on_remote_buf, remotesync.remote_tick
local remote_lines, socket_chans = remotesync.remote_lines, remotesync.socket_chans
local flush, freeze, thaw = remotesync.flush, remotesync.freeze, remotesync.thaw

describe('remotesync typing', function()
  local remote --- @type test.Session
  local addr --- @type string

  before_each(function()
    remote, addr = remotesync.start()
  end)

  after_each(function()
    remote:close()
  end)

  --- Creates a remote file and opens it in the local Nvim.
  ---
  --- @param lines string[]
  --- @return string path
  --- @return integer buf
  local function open_lines(lines)
    local path = new_file(table.concat(lines, '\n') .. '\n')
    return path, open(path)
  end

  --- @param path string Remote file, open in the current local buffer.
  --- @param expected string[]
  local function expect_both(path, expected)
    flush()
    eq(expected, n.buf_lines(0))
    eq(expected, remote_lines(path))
  end

  --- Checks that no error, warning or other message was shown on either side.
  local function expect_no_messages()
    eq('', n.exec_capture('messages'))
    eq(
      '',
      on_remote(function()
        return vim.fn.execute('messages')
      end)
    )
  end

  --- Waits until both sides have closed the connection.
  local function expect_closed()
    retry(nil, nil, function()
      eq({ {}, {} }, { socket_chans(), socket_chans(remote) })
    end)
  end

  --- Checks that the connection was closed with one warning. The remote text is still "one".
  ---
  --- @param path string
  local function expect_stopped(path)
    expect_closed()
    eq({ 'one' }, remote_lines(path))
    eq('remotesync: edits are no longer sent to the remote', n.exec_capture('messages'))
    eq('', api.nvim_get_vvar('errmsg')) -- It is a warning, not an error.
  end

  it('sends typed text while still in insert mode', function()
    local path = open_lines({ 'one', 'two' })
    feed('A typed<CR>more')
    retry(nil, nil, function()
      eq({ 'one typed', 'more', 'two' }, remote_lines(path))
    end)
    eq('i', api.nvim_get_mode().mode)
  end)

  it('never waits for a frozen remote, which catches up later', function()
    local path = open_lines({ 'one two', 'three', 'four' })
    freeze()
    feed('A new')
    eq({ 'one two new', 'three', 'four' }, n.buf_lines(0))
    feed('<Esc>gg0wj')
    eq({ 2, 4 }, api.nvim_win_get_cursor(0))
    feed('dd')
    eq({ 'one two new', 'four' }, n.buf_lines(0))
    feed('p')
    eq({ 'one two new', 'four', 'three' }, n.buf_lines(0))
    feed('u')
    eq({ 'one two new', 'four' }, n.buf_lines(0))
    thaw()
    expect_both(path, { 'one two new', 'four' })
  end)

  for name, case in pairs({
    ['deleting all lines'] = { 'dG', { '' } },
    ['deleting the last line'] = { 'Gdd', { 'd 4', 'a 1', 'c 3' } },
    ['pasting several lines'] = { '2yyGp', { 'd 4', 'a 1', 'c 3', 'b 2', 'd 4', 'a 1' } },
    [':substitute'] = { ':%s/ /-/<CR>', { 'd-4', 'a-1', 'c-3', 'b-2' } },
    ['undoing several changes'] = { 'ddGddAx<Esc>3u', { 'd 4', 'a 1', 'c 3', 'b 2' } },
    ['multibyte text'] = {
      'A 日本語 👨‍👩‍👧<Esc>',
      { 'd 4 日本語 👨‍👩‍👧', 'a 1', 'c 3', 'b 2' },
    },
    ['a NUL byte'] = { 'A<C-V>000z<Esc>', { 'd 4\0z', 'a 1', 'c 3', 'b 2' } },
    ['invalid UTF-8'] = {
      ':call setline(1, "d \\xff")<CR>cwe<Esc>',
      { 'e \255', 'a 1', 'c 3', 'b 2' },
    },
  }) do
    it('gives both sides the same text after ' .. name, function()
      local path = open_lines({ 'd 4', 'a 1', 'c 3', 'b 2' })
      feed(case[1])
      expect_both(path, case[2])
    end)
  end

  it('gives both sides the same number of equal lines', function()
    local path = open_lines({ 'same', 'same' })
    feed('yyp')
    expect_both(path, { 'same', 'same', 'same' })
    feed('dd')
    expect_both(path, { 'same', 'same' })
  end)

  it('sends only the changed lines', function()
    local path = open_lines({ 'one', 'two' })
    feed('Gothree<Esc>')
    flush()
    on_remote(function(p)
      vim.api.nvim_buf_attach(vim.fn.bufnr(p), false, {
        on_lines = function(_, _, _, first, last, new_last)
          _G.changed = { first, last, new_last }
        end,
      })
    end, path)
    feed('ggjA more<Esc>')
    flush()
    eq(
      { 1, 2, 2 },
      on_remote(function()
        return _G.changed
      end)
    )
  end)

  -- Nvim reports each of these changes wrongly.
  for name, case in pairs({
    [':append in an emptied buffer'] = { '"_dd:append<CR>x<CR>.<CR>', { 'x' } },
    [':diffput into an emptied buffer'] = {
      '"_dd:diffthis | vnew | call setline(1, "x") | diffthis | diffput | bwipeout!<CR>',
      { 'x' },
    },
    ['a visual put of an empty register in an emptied buffer'] = { '"_ddviwpix<Esc>', { 'x' } },
    ['<Enter> in Virtual Replace mode'] = { 'Otwo<Esc>gggRab<CR><Esc>', { 'ab', 'one' } },
  }) do
    it('gives both sides the same text after ' .. name, function()
      local path = open_lines({ 'one' })
      feed(case[1])
      expect_both(path, case[2])
    end)
  end

  it('compares the text only once after a command which changes many lines', function()
    local path = open_lines({ 'one', 'two', 'three' })
    n.exec_lua(function()
      -- It reads the lines too, whenever the remote's diagnostics arrive.
      vim.diagnostic.set = function() end
      _G.count = 0
      local get_lines = vim.api.nvim_buf_get_lines
      vim.api.nvim_buf_get_lines = function(...)
        _G.count = _G.count + 1
        return get_lines(...)
      end
    end)
    feed(':g/^/normal Ax<CR>')
    flush()
    eq(1, n.exec_lua('return _G.count'))
    eq({ 'onex', 'twox', 'threex' }, remote_lines(path))
  end)

  --- Makes one random edit in the current local buffer.
  ---
  --- @param text string
  local function random_edit(text)
    local count = api.nvim_buf_line_count(0)
    local row, other = math.random(count), math.random(count)
    local edits = {
      ('%dGA%s<CR>%s<Esc>'):format(row, text, text),
      ('%dGcc%s<Esc>'):format(row, text),
      ('%dGdd'):format(row),
      ('%dGyj%dGp'):format(row, other),
      'u',
      '3u',
      '<C-R>',
      ('%dGO%s<Esc>'):format(row, text),
      ('%dGc%dG%s<Esc>'):format(row, other, text),
    }
    feed(edits[math.random(#edits)])
  end

  it('gives both sides the same text after 200 random edits, half of them while frozen', function()
    math.randomseed(1) -- The same edits in every run.
    local path = open_lines({ 'one', 'two', 'three', 'four', 'five' })
    local text = n.buf_lines(0)
    local changes = 0
    freeze()
    for i = 1, 200 do
      random_edit('w' .. i)
      local new_text = n.buf_lines(0)
      changes = changes + (vim.deep_equal(text, new_text) and 0 or 1)
      text = new_text
      if i == 100 then
        thaw()
      end
    end
    ok(changes >= 100, 'at least 100 edits which change the text', changes)
    expect_both(path, text)
  end)

  it("does not send previews of 'inccommand'", function()
    local path = open_lines({ 'one', 'two' })
    n.exec_lua(function()
      vim.api.nvim_buf_attach(0, false, {
        preview = true,
        on_lines = function()
          _G.previewed = true
        end,
      })
    end)
    local before = remote_tick(path)
    feed(':%s/one/ONE')
    flush()
    eq(true, n.exec_lua('return _G.previewed'))
    eq(before, remote_tick(path))
    feed('<CR>')
    expect_both(path, { 'ONE', 'two' })
  end)

  it("sends other edits while a preview of 'inccommand' is shown", function()
    local path = open_lines({ 'one', 'two', 'three' })
    feed(':%s/two/TWO')
    api.nvim_buf_set_lines(0, 0, 1, true, { 'new' })
    expect_both(path, { 'new', 'two', 'three' })
    eq('c', api.nvim_get_mode().mode)
    feed('<Esc>')
    expect_both(path, { 'new', 'two', 'three' })
  end)

  for _, event in ipairs({ 'FileType *', 'BufWinEnter *', 'BufEnter *' }) do
    it(('sends what an autocommand for "%s" changes in open()'):format(event), function()
      command(('filetype on | autocmd %s call setline(1, "changed")'):format(event))
      local path = new_file('one\n', '.lua')
      open(path)
      expect_both(path, { 'changed' })
    end)
  end

  it('edits text which the remote has changed before', function()
    local path = new_file('one\n')
    on_remote(function(p)
      vim.cmd.edit(p)
      vim.api.nvim_buf_set_lines(0, -1, -1, true, { 'unsaved' })
    end, path)
    open(path)
    feed('A two<Esc>')
    expect_both(path, { 'one two', 'unsaved' })
  end)

  it('keeps two open files apart, also while one is hidden', function()
    local path1, buf1 = open_lines({ 'first' })
    local path2, buf2 = open_lines({ 'second' })
    feed('A 2<Esc>')
    expect_both(path2, { 'second 2' })
    command('buffer ' .. buf1)
    feed('A 1<Esc>')
    expect_both(path1, { 'first 1' })
    command('bwipeout! ' .. buf1)
    retry(nil, nil, function()
      eq(1, #socket_chans()) -- Or flush() uses a channel which is closing.
    end)
    eq(buf2, api.nvim_get_current_buf())
    feed('A again<Esc>')
    expect_both(path2, { 'second 2 again' })
  end)

  it('does not mix the edits of two local Nvims', function()
    local path = open_lines({ 'one' })
    local other = n.new_session(true)
    exec_lua_in(other, 2, function(a, p)
      vim.o.autoread = false -- Else it can read the first edit before it makes its own.
      require('nvim.remotesync').open(a, p)
    end, addr, path)

    feed('A first<Esc>')
    expect_both(path, { 'one first' })
    other:request('nvim_buf_set_lines', 0, 0, -1, true, { 'other' })
    flush(other)
    eq({ 'one first' }, remote_lines(path))
    feed('A again<Esc>')
    expect_both(path, { 'one first again' })
    other:close()
  end)

  for name, cmd in pairs({
    ['was changed'] = 'call setline(1, "remote")',
    ['cannot be changed'] = 'setlocal nomodifiable',
    ['was unloaded'] = 'bunload!',
    ['was wiped out'] = 'bwipeout!',
  }) do
    it(('drops this and all later edits if the remote buffer %s'):format(name), function()
      local path = open_lines({ 'one' })
      feed('A two<Esc>')
      expect_both(path, { 'one two' })

      on_remote_buf(path, cmd)
      local before = remote_lines(path)
      feed('A three<Esc>')
      flush()
      eq(before, remote_lines(path))

      remote:request('nvim_command', 'setlocal modifiable')
      feed('A four<Esc>')
      flush()
      eq(before, remote_lines(path))
      eq({ 'one two three four' }, n.buf_lines(0))
      expect_no_messages()
    end)
  end

  it('drops edits without an error if the remote buffer was wiped out', function()
    local path = open_lines({ 'one' })
    on_remote_buf(path, 'bwipeout!')
    on_remote(function()
      -- In a notification an error would only be logged.
      local edit = require('nvim.remotesync')._remote_edit
      require('nvim.remotesync')._remote_edit = function(...)
        _G.result = { pcall(edit, ...) }
      end
    end)
    feed('A two<Esc>')
    flush()
    eq(
      { true },
      on_remote(function()
        return _G.result
      end)
    )
  end)

  it('drops edits if the remote buffer was renamed', function()
    local path = open_lines({ 'one' })
    on_remote_buf(path, 'file Xother')
    feed('A two<Esc>')
    flush()
    local _, lines = remote:request('nvim_buf_get_lines', 0, 0, -1, true)
    eq({ 'one' }, lines)
  end)

  it('drops all later edits if the remote text changes while an edit is applied', function()
    local path = open_lines({ 'one', 'two' })
    on_remote_buf(path, 'set readonly | autocmd FileChangedRO * call append(0, "new")')
    feed('GA 2<Esc>')
    flush()
    local before = remote_lines(path)
    eq(3, #before)
    feed('A 3<Esc>')
    flush()
    eq(before, remote_lines(path))
  end)

  it('drops an edit which does not fit the remote text, and all later ones', function()
    local path = open_lines({ 'one' })
    n.exec_lua(function()
      local notify = vim.rpcnotify
      vim.rpcnotify = function(chan, method, code, args)
        args[3], args[4] = 5, 6 -- first, last
        vim.rpcnotify = notify
        return notify(chan, method, code, args)
      end
    end)
    feed('A x<Esc>')
    feed('A two<Esc>')
    flush()
    eq({ 'one' }, remote_lines(path))
  end)

  it('stops sending with one warning if the buffer is renamed', function()
    local path = open_lines({ 'one' })
    command('file Xmine')
    feed('A two<Esc>A three<Esc>')
    expect_stopped(path)
    eq({ 'one two three' }, n.buf_lines(0))
  end)

  it('stops sending with one warning if the buffer becomes a terminal', function()
    local path = open_lines({ 'one' })
    n.exec_lua(function()
      vim.api.nvim_chan_send(vim.api.nvim_open_term(0, {}), 'secret')
    end)
    expect_stopped(path)
  end)

  it('warns once if the connection is lost, and typing goes on', function()
    open_lines({ 'one' })
    remote:close()
    retry(nil, nil, function()
      eq({}, socket_chans())
    end)
    feed('A two<CR>three<Esc>')
    eq({ 'one two', 'three' }, n.buf_lines(0))
    command('bwipeout!') -- Closing the lost connection again gives no error.
    retry(nil, nil, function()
      eq('remotesync: edits are no longer sent to the remote', n.exec_capture('messages'))
    end)
  end)

  for _, cmd in ipairs({ 'bdelete!', 'bwipeout!', 'noautocmd edit!' }) do
    it((':%s closes the connection and leaves the remote buffer as it is'):format(cmd), function()
      local path = open_lines({ 'one' })
      feed('A two<Esc>')
      flush()
      command(cmd)
      eq({ '' }, n.buf_lines(0))
      feed('Aafter<Esc>') -- Not sent: the connection belonged to the unloaded text.
      expect_closed()
      eq({ 'one two' }, remote_lines(path))
      expect_no_messages()
    end)
  end

  it('sends nothing if the buffer gets other text right after an edit', function()
    local path = open_lines({ 'one' })
    command('call setline(1, "two") | noautocmd edit! | call setline(1, "other")')
    expect_closed()
    eq({ 'other' }, n.buf_lines(0))
    eq({ 'one' }, remote_lines(path))
    expect_no_messages()
  end)

  it('rejects API calls which the remote sends later', function()
    open_lines({ 'one' })
    local request = { socket_chans(remote)[1], 'nvim_command', 'let g:pwned = 1' }
    local _, err = remote:request('nvim_call_function', 'rpcrequest', request)
    matches('Rejected API call from untrusted peer: nvim_command', err[2])
    eq(0, n.fn.exists('g:pwned'))
  end)
end)
