-- Tests for noticing that something changed on the remote, when the user comes back to the buffer.

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')
local exec_lua_in = require('test.functional.testnvim.exec_lua')
local remotesync = require('test.functional.plugin.remotesync.testutil')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, matches, retry = t.eq, t.matches, t.retry
local api, command, feed = n.api, n.command, n.feed
local new_file, on_remote, open = remotesync.new_file, remotesync.on_remote, remotesync.open
local on_remote_buf, remote_lines = remotesync.on_remote_buf, remotesync.remote_lines
local socket_chans, flush = remotesync.socket_chans, remotesync.flush
local cut, freeze, thaw = remotesync.cut, remotesync.freeze, remotesync.thaw

describe('remotesync, coming back to a buffer,', function()
  local remote --- @type test.Session
  local addr --- @type string

  before_each(function()
    remote, addr = remotesync.start()
  end)

  after_each(function()
    remote:close()
  end)

  local changed = 'remotesync: changed on the remote, :w! overwrites, :e! reads it again'
  local removed = 'remotesync: removed on the remote, :w! writes it again'
  local failed = 'remotesync: cannot check the remote file, :write connects again'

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

  local function messages()
    -- A warning is shown one round of the event loop after the check: wait for both.
    api.nvim_eval('1')
    api.nvim_eval('1')
    return n.exec_capture('messages')
  end

  --- Fires FocusGained, and waits for the check. Typed keys could overtake it.
  local function focus()
    command('doautocmd FocusGained')
    api.nvim_eval('1') -- Answered after the check.
  end

  --- Changes the file, types, and comes back, so that a warning is shown.
  ---
  --- @param path string
  local function make_conflict(path)
    feed('A mine<Esc>')
    flush()
    t.write_file(path, 'theirs\n', true)
    focus()
    eq(changed, messages())
    eq({ 'one mine' }, n.buf_lines(0))
  end

  describe('without unsaved changes,', function()
    it('shows the new text of the file after FocusGained, without a message', function()
      local path = open_one()
      t.write_file(path, 'new\nmore\n', true)
      focus()
      eq({ 'new', 'more' }, n.buf_lines(0))
      eq(false, is_modified())
      eq('', messages())
      eq(1, #socket_chans())
      feed('A!<Esc>')
      command('write')
      eq('new!\nmore\n', read(path))
    end)

    it('shows the new text of the file after :buffer', function()
      local path, buf = open_one()
      command('enew')
      t.write_file(path, 'new\n', true)
      command('buffer ' .. buf)
      eq({ 'new' }, n.buf_lines(0))
      eq(false, is_modified())
    end)

    it('notices the focus of a UI', function()
      Screen.new(40, 5)
      local path = open_one()
      t.write_file(path, 'new\n', true)
      api.nvim_ui_set_focus(false)
      api.nvim_ui_set_focus(true)
      eq({ 'new' }, n.buf_lines(0))
    end)

    it('keeps cursor, view and marks', function()
      local lines = {}
      for i = 1, 100 do
        lines[i] = 'line ' .. i
      end
      local path = new_file(table.concat(lines, '\n') .. '\n')
      open(path)
      command('set nowrap | split | 30 | normal! zt3l')
      command('wincmd w | 60 | normal! zz2l')
      command('normal! ma')
      local function views()
        return n.exec_lua(function()
          return vim.tbl_map(function(win)
            return vim.api.nvim_win_call(win, function()
              return { vim.fn.winsaveview().topline, vim.api.nvim_win_get_cursor(0) }
            end)
          end, vim.api.nvim_list_wins())
        end)
      end
      local before = views()
      lines[1] = 'new'
      table.insert(lines, 2, 'added')
      t.write_file(path, table.concat(lines, '\n') .. '\n', true)
      focus()
      eq(lines, n.buf_lines(0))
      for _, view in ipairs(before) do -- A line was added above, and both stay on their text.
        view[1], view[2][1] = view[1] + 1, view[2][1] + 1
      end
      eq(before, views())
      eq('line 60', n.fn.getline("'a"))
    end)

    it('moves a cursor which is beyond the end of the shorter file', function()
      local path = new_file('one\ntwo\nthree\n')
      open(path)
      command('normal! G$')
      command('split')
      t.write_file(path, '1\n', true)
      focus()
      eq({ '1' }, n.buf_lines(0))
      eq({ 1, 0 }, api.nvim_win_get_cursor(0))
      command('wincmd w')
      eq({ 1, 0 }, api.nvim_win_get_cursor(0))
    end)

    it('lets undo go back to the old text, which then counts as unsaved', function()
      local path = open_one()
      t.write_file(path, 'new\n', true)
      focus()
      feed('u')
      eq({ 'one' }, n.buf_lines(0))
      eq(true, is_modified())
      flush()
      eq({ 'one' }, remote_lines(path))
      command('write')
      eq('one\n', read(path))
    end)

    it("works if 'modifiable' is off", function()
      local path = open_one()
      command('set nomodifiable')
      t.write_file(path, 'new\n', true)
      focus()
      eq({ 'new' }, n.buf_lines(0))
      eq(false, api.nvim_get_option_value('modifiable', {}))
    end)

    it('shows what another local Nvim saved', function()
      local path = open_one()
      local other = n.new_session(true)
      exec_lua_in(other, 2, function(a, p)
        require('nvim.remotesync').open(a, p)
        vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'other' })
        vim.cmd.write()
      end, addr, path)
      focus()
      eq({ 'other' }, n.buf_lines(0))
      eq(false, is_modified())
      other:close()
    end)

    it('shows unsaved text of the remote as unsaved', function()
      local path = open_one()
      on_remote_buf(path, 'call setline(1, "remote")')
      focus()
      eq({ 'remote' }, n.buf_lines(0))
      eq(true, is_modified())
      eq('', messages())
    end)

    it('warns once if the file also changed below unsaved text of the remote', function()
      local path = open_one()
      on_remote_buf(path, 'call setline(1, "remote")')
      t.write_file(path, 'theirs\n', true)
      focus()
      eq({ 'remote' }, n.buf_lines(0))
      eq('', messages())
      focus()
      focus()
      eq(changed, messages())
    end)

    it('shows unsaved text of the remote for a file which does not exist yet', function()
      local path = t.tmpname(false)
      open(path)
      on_remote_buf(path, 'call setline(1, "remote")')
      focus()
      eq({ 'remote' }, n.buf_lines(0))
      eq('', messages())
    end)

    for _, cmd in ipairs({ 'bunload!', 'bwipeout!' }) do
      it(('says nothing if the remote only ran :%s'):format(cmd), function()
        local path = open_one()
        on_remote_buf(path, cmd)
        focus()
        eq({ 'one' }, n.buf_lines(0))
        eq(false, is_modified())
        eq('', messages())
        eq({ 'one' }, remote_lines(path))
        feed('u') -- There is no change to undo.
        eq(false, is_modified())
      end)
    end

    it('reads the file in insert mode, and typing goes on', function()
      local path = open_one()
      feed('A mine<Cmd>write<CR>')
      api.nvim_eval('1') -- Wait for the save.
      t.write_file(path, 'new\n', true)
      api.nvim_exec_autocmds('FocusGained', {})
      retry(nil, nil, function()
        eq({ 'new' }, n.buf_lines(0))
      end)
      eq('i', api.nvim_get_mode().mode)
      feed('!<Esc>')
      eq({ 'new!' }, n.buf_lines(0))
      feed('u') -- Undoes what was typed after it only.
      eq({ 'new' }, n.buf_lines(0))
      feed('u') -- And then what was read, not what was typed before.
      eq({ 'one mine' }, n.buf_lines(0))
    end)

    for what, keys in pairs({
      ['the command line is open'] = ':%s/one/x',
      [':substitute asks to confirm'] = ':%s/one/x/c<CR>',
    }) do
      it('changes nothing while ' .. what, function()
        local path = open_one()
        feed(keys)
        t.write_file(path, 'new\n', true)
        api.nvim_exec_autocmds('FocusGained', {})
        api.nvim_eval('1') -- The check is done before this is answered.
        feed('<Esc>')
        eq({ 'one' }, n.buf_lines(0))
        focus()
        eq({ 'new' }, n.buf_lines(0))
      end)
    end

    it('only asks a short question if nothing changed', function()
      local path = open_one()
      local tick = api.nvim_buf_get_changedtick(0)
      local remote_tick = remotesync.remote_tick(path)
      n.exec_lua(function()
        local request = vim.rpcrequest
        _G.requests = {}
        vim.rpcrequest = function(chan, opts, ...)
          local answer = request(chan, opts, ...)
          table.insert(_G.requests, { opts.timeout, answer })
          return answer
        end
      end)
      focus()
      eq({ { 1000, '' } }, n.exec_lua('return _G.requests')) -- It waits one second at most.
      eq(tick, api.nvim_buf_get_changedtick(0))
      eq(remote_tick, remotesync.remote_tick(path))
      eq('', messages())
    end)

    it('does not ask for a buffer which is only passed by', function()
      local path, buf = open_one()
      local _, other = open_one()
      t.write_file(path, 'new\n', true)
      command(('buffer %d | buffer %d'):format(buf, other))
      eq({ 'one' }, n.buf_lines(buf))
    end)
  end)

  describe('with unsaved changes,', function()
    it('keeps the text and warns once for each change', function()
      local path = open_one()
      make_conflict(path)
      focus()
      focus()
      eq(changed, messages())
      feed('A too<Esc>') -- Edits which the remote applies are not another change.
      flush()
      focus()
      eq(changed, messages())
      command('messages clear')
      t.write_file(path, 'again\n', true)
      focus()
      focus()
      eq(changed, messages())
      eq({ 'one mine too' }, n.buf_lines(0))
      eq(true, is_modified())
      eq('again\n', read(path))
    end)

    it('warns again if the file changed back and then again', function()
      local path = open_one()
      make_conflict(path)
      command('messages clear')
      t.write_file(path, 'one\n', true)
      focus()
      eq('', messages())
      t.write_file(path, 'theirs\n', true)
      focus()
      eq(changed, messages())
    end)

    it('lets :write! overwrite after the warning', function()
      local path = open_one()
      make_conflict(path)
      command('write!')
      eq('one mine\n', read(path))
      command('messages clear')
      focus()
      eq('', messages())
    end)

    it('lets :edit! read the file after the warning', function()
      local path = open_one()
      make_conflict(path)
      command('edit!')
      eq({ 'theirs' }, n.buf_lines(0))
      eq(false, is_modified())
    end)

    it('warns again if the remote buffer changes again', function()
      local path = open_one()
      feed('A mine<Esc>')
      flush()
      for _, line in ipairs({ 'first', 'second' }) do
        command('messages clear')
        on_remote_buf(path, ('call setline(1, "%s")'):format(line))
        focus()
        focus()
        eq(changed, messages())
      end
      eq({ 'one mine' }, n.buf_lines(0))
    end)

    it('notices a change of an edit which was not sent yet', function()
      local path = open_one()
      t.write_file(path, 'theirs\n', true)
      n.exec_lua(function()
        vim.api.nvim_buf_set_lines(0, 0, -1, true, { 'mine' })
        vim.cmd('doautocmd FocusGained')
      end)
      eq({ 'mine' }, n.buf_lines(0))
      eq(changed, messages())
    end)
  end)

  local noautoread = { ['is off'] = 'set noautoread', ['is off locally'] = 'setl noautoread' }
  for what, cmd in pairs(noautoread) do
    it(("only warns if 'autoread' %s"):format(what), function()
      local path = open_one()
      command(cmd)
      t.write_file(path, 'theirs\n', true)
      focus()
      focus()
      eq({ 'one' }, n.buf_lines(0))
      eq(false, is_modified())
      eq(changed, messages())
      command('edit')
      eq({ 'theirs' }, n.buf_lines(0))
    end)
  end

  it('keeps the text if the file was removed, and warns once', function()
    local path = open_one()
    assert(os.remove(path))
    focus()
    focus()
    eq({ 'one' }, n.buf_lines(0))
    eq(removed, messages())
    command('write!')
    eq('one\n', read(path))
  end)

  -- Nvim can set 'modified' when it notices that the file of a buffer is gone.
  for _, cmd in ipairs({ 'set modified', 'bwipeout!' }) do
    it(('keeps the text if the file was removed and the remote ran :%s'):format(cmd), function()
      local path = open_one()
      assert(os.remove(path))
      on_remote_buf(path, cmd)
      focus()
      eq({ 'one' }, n.buf_lines(0))
      eq(removed, messages())
    end)
  end

  for what, cmd in pairs({ ['saved it before'] = 'write!', ['read it after'] = '' }) do
    it('keeps the text of a removed file if another local Nvim ' .. what, function()
      local path = open_one()
      local other = n.new_session(true)
      local function open_in_other()
        exec_lua_in(other, 2, function(a, p)
          require('nvim.remotesync').open(a, p)
        end, addr, path)
      end
      if cmd ~= '' then
        open_in_other()
        other:request('nvim_command', cmd)
      end
      assert(os.remove(path))
      if cmd == '' then
        open_in_other()
      end
      focus()
      eq({ 'one' }, n.buf_lines(0))
      eq(removed, messages())
      other:close()
    end)
  end

  it('puts no text into a buffer which was renamed', function()
    local path = open_one()
    command('file Xmine')
    t.write_file(path, 'new\n', true)
    focus()
    eq({ 'one' }, n.buf_lines(0))
    eq('', messages())
  end)

  it('puts no text into a buffer which :noautocmd edit! just emptied', function()
    local path = open_one()
    t.write_file(path, 'new\n', true)
    command('noautocmd edit! | doautocmd FocusGained') -- The connection is still closing.
    eq({ '' }, n.buf_lines(0))
    eq('', messages())
  end)

  it('says nothing after :write was refused because the remote was restarted', function()
    local path = open_one()
    remote = remotesync.restart()
    retry(nil, nil, function()
      eq({}, socket_chans())
    end)
    t.pcall_err(command, 'write')
    command('messages clear')
    focus()
    eq({ 'one' }, n.buf_lines(0))
    eq('', messages())
    command('write!')
    eq('one\n', read(path))
  end)

  it('asks nothing and does not connect if the connection is lost', function()
    local path = open_one()
    cut()
    t.write_file(path, 'new\n', true)
    focus()
    eq({ 'one' }, n.buf_lines(0))
    eq('', messages())
    eq({}, socket_chans())
  end)

  --- Checks that the connection was given up with one warning, and that :write still saves.
  ---
  --- @param path string
  local function expect_given_up(path)
    eq(failed, messages())
    eq(false, is_modified())
    retry(nil, nil, function()
      eq({}, socket_chans())
    end)
    feed('A two<Esc>')
    eq(true, is_modified())
    focus()
    eq(failed, messages())
    command('write')
    eq('one two\n', read(path))
  end

  it('waits only once, and only shortly, for a remote which does not answer', function()
    local path = open_one()
    freeze()
    n.exec_lua(function()
      require('nvim.remotesync')._check_timeout = 100
    end)
    -- Also a second check which is already waiting to run.
    command('doautocmd FocusGained | doautocmd FocusGained')
    eq(failed, messages())
    thaw()
    expect_given_up(path)
  end)

  it('gives up the connection if the remote fails to answer', function()
    local path = open_one()
    on_remote(function()
      require('nvim.remotesync')._remote_check = function()
        error('boom')
      end
    end)
    focus()
    expect_given_up(path)
  end)

  it('gives up the connection if the answer is malformed', function()
    local path = open_one()
    on_remote(function()
      require('nvim.remotesync')._remote_check = function()
        return 5
      end
    end)
    focus()
    expect_given_up(path)
  end)

  it('gives up the connection if reading the file fails', function()
    local path = open_one()
    on_remote(function()
      require('nvim.remotesync')._remote_open = function()
        return {}
      end
    end)
    t.write_file(path, 'new\n', true)
    focus()
    eq({ 'one' }, n.buf_lines(0))
    eq(failed, messages())
    retry(nil, nil, function()
      eq({}, socket_chans())
    end)
  end)
end)
