-- Tests for sending local edits to the remote with require('nvim.remotesync').

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local exec_lua_in = require('test.functional.testnvim.exec_lua')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, ok, matches, retry = t.eq, t.ok, t.matches, t.retry
local api, command, feed = n.api, n.command, n.feed

describe('remotesync typing', function()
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
  --- @return string path
  local function new_file(text)
    local path = t.tmpname(false)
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

  --- Creates a remote file with `lines` and opens it in the local Nvim.
  ---
  --- @param lines string[]
  --- @return string path, integer buf
  local function open_lines(lines)
    local path = new_file(table.concat(lines, '\n') .. '\n')
    local buf = open(path)
    return path, buf
  end

  --- @param path string
  --- @return string[]
  local function remote_lines(path)
    return on_remote(function(p)
      local buf = vim.fn.bufnr(p)
      return vim.api.nvim_buf_get_lines(buf, 0, -1, true)
    end, path)
  end

  --- @param path string
  --- @param expected? string[]
  local function expect_synced(path, expected)
    retry(nil, nil, function()
      local local_lines = n.buf_lines(0)
      local rem = remote_lines(path)
      eq(local_lines, rem)
      if expected then
        eq(expected, rem)
      end
    end)
  end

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

  --- @return integer
  local function remote_chan_count()
    return on_remote(function()
      return #vim.api.nvim_list_chans()
    end)
  end

  local function record_notifications()
    n.exec_lua(function()
      _G.notes = {}
      vim.notify = function(msg, level)
        table.insert(_G.notes, { msg = msg, level = level })
      end
    end)
  end

  --- @return { msg: string, level: integer }[]
  local function notifications()
    return n.exec_lua(function()
      return _G.notes
    end)
  end

  local function count_remote_edits()
    on_remote(function()
      local rs = require('nvim.remotesync')
      local orig = rs._remote_edit
      _G.edits = 0
      _G.edit_err = nil
      rs._remote_edit = function(...)
        _G.edits = _G.edits + 1
        local ok, err = pcall(orig, ...)
        if not ok then
          _G.edit_err = err
        end
      end
    end)
  end

  --- @param expected integer
  local function wait_remote_edits(expected)
    retry(nil, nil, function()
      eq(
        expected,
        on_remote(function()
          return _G.edits
        end)
      )
    end)
    eq(
      nil,
      on_remote(function()
        return _G.edit_err
      end)
    )
  end

  it('sends typed text to the remote while still in insert mode', function()
    local path = open_lines({ 'one', 'two' })
    feed('A typed<CR>more')
    expect_synced(path, { 'one typed', 'more', 'two' })
    eq('i', api.nvim_get_mode().mode)
  end)

  it(
    'applies keys locally at once while the remote is frozen, and syncs after it resumes',
    function()
      local old = { 'one two', 'three', 'four' }
      local path = open_lines(old)
      local ready = t.tmpname(false)
      local gate = t.tmpname(false)

      remote:notify(
        'nvim_exec_lua',
        [[
        local p, ready_path, gate_path = ...
        local buf = vim.fn.bufnr(p)
        local f = assert(io.open(ready_path, 'w'))
        f:close()
        local deadline = vim.uv.hrtime() + 10e9
        while not vim.uv.fs_stat(gate_path) and vim.uv.hrtime() < deadline do
          vim.uv.sleep(10)
        end
        _G.before_thaw = vim.api.nvim_buf_get_lines(buf, 0, -1, true)
      ]],
        { path, ready, gate }
      )
      retry(nil, nil, function()
        eq(true, vim.uv.fs_stat(ready) ~= nil)
      end)

      local start = vim.uv.hrtime()
      feed('A new<Esc>')
      eq({ 'one two new', 'three', 'four' }, n.buf_lines(0))
      feed('gg0w')
      eq({ 1, 4 }, api.nvim_win_get_cursor(0))
      feed('j0')
      eq({ 2, 0 }, api.nvim_win_get_cursor(0))
      feed('dd')
      eq({ 'one two new', 'four' }, n.buf_lines(0))
      feed('p')
      eq({ 'one two new', 'four', 'three' }, n.buf_lines(0))
      feed('u')
      eq({ 'one two new', 'four' }, n.buf_lines(0))
      local ms = (vim.uv.hrtime() - start) / 1e6
      ok(ms < 2000, 'keys do not wait for the remote (under 2000 ms)', ms)

      t.write_file(gate, '')
      expect_synced(path, { 'one two new', 'four' })
      eq(
        old,
        on_remote(function()
          return _G.before_thaw
        end)
      )
    end
  )

  local start_lines = { 'delta 4', 'alpha 1', 'echo 5', 'charlie 3', 'bravo 2' }

  --- @type { name: string, run: fun(path: string), expected: string[] }[]
  local cases = {
    {
      name = 'deleting several lines',
      run = function()
        feed('2G3dd')
      end,
      expected = { 'delta 4', 'bravo 2' },
    },
    {
      name = 'deleting all lines',
      run = function()
        feed('ggdG')
      end,
      expected = { '' },
    },
    {
      name = 'deleting the last line',
      run = function()
        feed('Gdd')
      end,
      expected = { 'delta 4', 'alpha 1', 'echo 5', 'charlie 3' },
    },
    {
      name = 'pasting several lines',
      run = function()
        feed('gg2yyGp')
      end,
      expected = {
        'delta 4',
        'alpha 1',
        'echo 5',
        'charlie 3',
        'bravo 2',
        'delta 4',
        'alpha 1',
      },
    },
    {
      name = 'substituting over the whole file',
      run = function()
        feed(':%s/ /-/<CR>')
      end,
      expected = { 'delta-4', 'alpha-1', 'echo-5', 'charlie-3', 'bravo-2' },
    },
    {
      name = 'sorting',
      run = function()
        feed(':sort<CR>')
      end,
      expected = { 'alpha 1', 'bravo 2', 'charlie 3', 'delta 4', 'echo 5' },
    },
    {
      name = 'joining lines',
      run = function()
        feed('gg3J')
      end,
      expected = { 'delta 4 alpha 1 echo 5', 'charlie 3', 'bravo 2' },
    },
    {
      name = 'a visual block insert',
      run = function()
        feed('gg0<C-V>GI> <Esc>')
      end,
      expected = { '> delta 4', '> alpha 1', '> echo 5', '> charlie 3', '> bravo 2' },
    },
    {
      name = 'undoing several changes at once',
      run = function(path)
        feed('ggddGddggAx<Esc>')
        expect_synced(path, { 'alpha 1x', 'echo 5', 'charlie 3' })
        feed('3u')
      end,
      expected = start_lines,
    },
    {
      name = 'redo',
      run = function(path)
        feed('ggdd')
        expect_synced(path, { 'alpha 1', 'echo 5', 'charlie 3', 'bravo 2' })
        feed('u')
        expect_synced(path, start_lines)
        feed('<C-R>')
      end,
      expected = { 'alpha 1', 'echo 5', 'charlie 3', 'bravo 2' },
    },
    {
      name = 'multibyte text',
      run = function()
        feed('Go日本語 🎉👨‍👩‍👧<Esc>')
      end,
      expected = {
        'delta 4',
        'alpha 1',
        'echo 5',
        'charlie 3',
        'bravo 2',
        '日本語 🎉👨‍👩‍👧',
      },
    },
    {
      name = 'a line with a NUL byte',
      run = function()
        api.nvim_buf_set_lines(0, 1, 2, true, { 'a\0b' })
      end,
      expected = { 'delta 4', 'a\0b', 'echo 5', 'charlie 3', 'bravo 2' },
    },
    {
      name = 'changing a line with bytes which are not valid UTF-8',
      run = function(path)
        api.nvim_buf_set_lines(0, 1, 2, true, { 'alpha \255\254\195 1' })
        expect_synced(path, {
          'delta 4',
          'alpha \255\254\195 1',
          'echo 5',
          'charlie 3',
          'bravo 2',
        })
        feed('2G0cwomega<Esc>')
      end,
      expected = { 'delta 4', 'omega \255\254\195 1', 'echo 5', 'charlie 3', 'bravo 2' },
    },
  }

  for _, case in ipairs(cases) do
    it('syncs after ' .. case.name, function()
      local path = open_lines(start_lines)
      case.run(path)
      expect_synced(path, case.expected)
    end)
  end

  --- Makes one random edit in the local buffer, with keys or with the API.
  ---
  --- @param i integer Number of the edit, makes its text unique.
  local function random_edit(i)
    local count = api.nvim_buf_line_count(0)
    local row, other = math.random(count), math.random(count)
    local text = ('w%d'):format(i)
    local keys = math.random(2) == 1
    local kind = math.random(6)

    if kind == 5 then
      feed('u')
    elseif kind == 6 then
      feed('u')
      feed('<C-R>')
      feed('u')
      feed('<C-R>')
    elseif keys then
      local typed = {
        ('%dGA %s<CR>%s<Esc>'):format(row, text, text),
        ('%dGdd'):format(row),
        ('%dGcc%s<Esc>'):format(row, text),
        ('%dGyy%dGp'):format(row, other),
      }
      feed(typed[kind])
    else
      if kind == 1 then
        api.nvim_buf_set_lines(0, row, row, true, { text, text })
      elseif kind == 2 then
        api.nvim_buf_set_lines(0, row - 1, row, true, {})
      elseif kind == 3 then
        local len = #api.nvim_buf_get_lines(0, row - 1, row, true)[1]
        api.nvim_buf_set_text(0, row - 1, math.random(0, len), row - 1, len, { text })
      else
        local lines = api.nvim_buf_get_lines(0, row - 1, math.min(row + 2, count), true)
        api.nvim_buf_set_lines(0, other, other, true, lines)
      end
      command('let &undolevels = &undolevels')
    end
  end

  it('ends with the same text after 200 random edits while the remote is slow', function()
    local seed = tonumber(os.getenv('REMOTESYNC_SEED')) or (vim.uv.hrtime() % 2 ^ 31)
    local success, err = pcall(function()
      record_notifications()
      math.randomseed(seed)
      local start = { 'one', 'two', 'three', 'four', 'five' }
      local path = open_lines(start)
      on_remote(function()
        local rs = require('nvim.remotesync')
        local orig = rs._remote_edit
        rs._remote_edit = function(...)
          vim.uv.sleep(math.random(0, 3))
          return orig(...)
        end
      end)

      local changes = 0
      local before = n.buf_lines(0)
      for i = 1, 200 do
        random_edit(i)
        local after = n.buf_lines(0)
        if not vim.deep_equal(before, after) then
          changes = changes + 1
        end
        before = after
      end

      ok(changes >= 100, 'at least 100 edits changed the text', changes)
      ok(not vim.deep_equal(start, before), 'text differs from the start', before)
      expect_synced(path, before)
      eq({}, notifications())
      eq('', api.nvim_get_vvar('errmsg'))
      eq(
        '',
        on_remote(function()
          return vim.v.errmsg
        end)
      )
    end)
    assert(success, ('REMOTESYNC_SEED=%.0f: %s'):format(seed, vim.inspect(err)))
  end)

  for _, mode in ipairs({ 'nosplit', 'split' }) do
    it(("does not send 'inccommand=%s' previews to the remote"):format(mode), function()
      command('set inccommand=' .. mode)
      count_remote_edits()
      local path = open_lines({ 'one', 'two' })
      local tick = on_remote(function(p)
        return vim.api.nvim_buf_get_changedtick(vim.fn.bufnr(p))
      end, path)

      feed(':%s/one/ONE')
      retry(nil, nil, function()
        eq('c', api.nvim_get_mode().mode)
      end)
      eq({ 'one', 'two' }, remote_lines(path))
      eq(
        tick,
        on_remote(function(p)
          return vim.api.nvim_buf_get_changedtick(vim.fn.bufnr(p))
        end, path)
      )

      feed('<Esc>')
      retry(nil, nil, function()
        eq('n', api.nvim_get_mode().mode)
      end)
      feed(':%s/one/ONE<CR>')
      expect_synced(path, { 'ONE', 'two' })
      -- Only the committed substitution was sent, never a preview edit.
      eq(
        1,
        on_remote(function()
          return _G.edits
        end)
      )
    end)
  end

  it('syncs two open remote files independently', function()
    local path1, buf1 = open_lines({ 'first' })
    command('split')
    local path2 = open_lines({ 'second' })
    local before = remote_chan_count()

    feed('A 2<Esc>')
    expect_synced(path2, { 'second 2' })
    eq({ 'first' }, remote_lines(path1))

    command('wincmd w')
    feed('A 1<Esc>')
    expect_synced(path1, { 'first 1' })
    eq({ 'second 2' }, remote_lines(path2))

    command('bwipeout! ' .. buf1)
    retry(nil, nil, function()
      eq(before - 1, remote_chan_count())
    end)
    feed('A again<Esc>')
    expect_synced(path2, { 'second 2 again' })
  end)

  it('keeps two local Nvims editing the same file from mixing their edits', function()
    count_remote_edits()
    local path = open_lines({ 'start' })
    local other = n.new_session(true)
    local other_exec = function(fn, ...)
      return exec_lua_in(other, 2, fn, ...)
    end
    other_exec(function(a, p)
      require('nvim.remotesync').open(a, p)
    end, addr, path)

    feed('A main1<Esc>')
    wait_remote_edits(1)
    expect_synced(path, { 'start main1' })

    other_exec(function()
      vim.api.nvim_buf_set_lines(0, 0, 1, true, { 'other1' })
    end)
    wait_remote_edits(2)
    eq({ 'start main1' }, remote_lines(path))

    feed('A main2<Esc>')
    wait_remote_edits(3)
    expect_synced(path, { 'start main1 main2' })

    other_exec(function()
      vim.api.nvim_buf_set_lines(0, 0, 1, true, { 'other2' })
    end)
    wait_remote_edits(4)
    eq({ 'start main1 main2' }, remote_lines(path))
    other:close()
  end)

  it('drops this and later edits if something else changed the remote buffer', function()
    count_remote_edits()
    local path = open_lines({ 'line1', 'line2' })
    feed('A a<Esc>')
    wait_remote_edits(1)
    expect_synced(path, { 'line1 a', 'line2' })

    on_remote(function(p)
      vim.api.nvim_buf_set_lines(vim.fn.bufnr(p), 1, 2, true, { 'remote' })
    end, path)

    feed('A b<Esc>')
    wait_remote_edits(2)
    eq({ 'line1 a', 'remote' }, remote_lines(path))
    eq({ 'line1 a b', 'line2' }, n.buf_lines(0))

    on_remote(function(p)
      vim.api.nvim_buf_set_lines(vim.fn.bufnr(p), 1, 2, true, { 'line2' })
    end, path)

    feed('A c<Esc>')
    wait_remote_edits(3)
    eq({ 'line1 a', 'line2' }, remote_lines(path))
    eq({ 'line1 a b c', 'line2' }, n.buf_lines(0))
    eq('', api.nvim_get_vvar('errmsg'))
    eq(
      '',
      on_remote(function()
        return vim.v.errmsg
      end)
    )
  end)

  for _, cmd in ipairs({ 'bwipeout!', 'bunload!' }) do
    it(('drops edits without error if the remote buffer is closed with :%s'):format(cmd), function()
      count_remote_edits()
      on_remote(function()
        vim.cmd('edit Xother')
      end)
      local path = open_lines({ 'line1' })
      on_remote(function(p, c)
        vim.cmd(c .. ' ' .. vim.fn.bufnr(p))
      end, path, cmd)

      feed('A a<Esc>')
      feed('A b<Esc>')
      wait_remote_edits(2)
      eq(
        false,
        on_remote(function(p)
          return vim.api.nvim_buf_is_loaded(vim.fn.bufnr(p))
        end, path)
      )
      eq('', api.nvim_get_vvar('errmsg'))
      eq(
        '',
        on_remote(function()
          return vim.v.errmsg
        end)
      )
    end)
  end

  it(
    'drops edits without error if the remote buffer becomes unmodifiable, and does not resume',
    function()
      count_remote_edits()
      local path = open_lines({ 'a' })
      on_remote(function(p)
        vim.bo[vim.fn.bufnr(p)].modifiable = false
      end, path)
      feed('Ab<Esc>')
      wait_remote_edits(1)
      eq({ 'a' }, remote_lines(path))

      on_remote(function(p)
        vim.bo[vim.fn.bufnr(p)].modifiable = true
      end, path)
      feed('Ac<Esc>')
      wait_remote_edits(2)
      eq({ 'a' }, remote_lines(path))
      eq({ 'abc' }, n.buf_lines(0))
      eq(
        '',
        on_remote(function()
          return vim.v.errmsg
        end)
      )
    end
  )

  it('warns once, keeps the text, and lets typing go on if the connection is lost', function()
    record_notifications()
    local path = open_lines({ 'one' })
    feed('A synced<Esc>')
    expect_synced(path, { 'one synced' })

    remote:close()
    retry(nil, nil, function()
      eq({}, socket_chans())
    end)

    feed('A after1<Esc>')
    retry(nil, nil, function()
      eq(1, #notifications())
    end)
    local note = notifications()[1]
    matches('^remotesync: ', note.msg)
    eq(n.exec_lua('return vim.log.levels.WARN'), note.level)
    eq({ 'one synced after1' }, n.buf_lines(0))

    feed('A after2<CR>second<Esc>')
    eq({ 'one synced after1 after2', 'second' }, n.buf_lines(0))
    eq(1, #notifications())
    eq('', api.nvim_get_vvar('errmsg'))

    command('bwipeout!')
    eq(1, #notifications())
    eq('', api.nvim_get_vvar('errmsg'))
  end)

  for _, cmd in ipairs({ 'bdelete!', 'bwipeout!', 'bunload!' }) do
    it(('closes the connection on :%s and leaves the remote buffer'):format(cmd), function()
      record_notifications()
      command('edit Xother')
      local before = remote_chan_count()
      local path = open_lines({ 'one', 'two' })
      feed('Go three<Esc>')
      expect_synced(path, { 'one', 'two', ' three' })
      eq(before + 1, remote_chan_count())

      command(cmd)
      retry(nil, nil, function()
        eq(before, remote_chan_count())
        eq({}, socket_chans())
      end)
      eq({}, notifications())
      eq('', api.nvim_get_vvar('errmsg'))
      eq({ 'one', 'two', ' three' }, remote_lines(path))

      on_remote(function(p)
        local buf = vim.fn.bufnr(p)
        assert(vim.api.nvim_buf_is_loaded(buf))
        vim.api.nvim_buf_set_lines(buf, -1, -1, true, { 'four' })
        assert(vim.v.errmsg == '')
      end, path)
      eq({ 'one', 'two', ' three', 'four' }, remote_lines(path))

      -- Reopening needs :bwipeout! if :bdelete!/:bunload! left the buffer entry.
      if cmd ~= 'bwipeout!' then
        command('bwipeout! ' .. n.fn.bufnr('remotesync://'))
      end
      open(path)
      feed('GA five<Esc>')
      expect_synced(path, { 'one', 'two', ' three', 'four five' })
    end)
  end

  it('closes cleanly when unloading a buffer after the remote already disconnected', function()
    record_notifications()
    open_lines({ 'one' })
    remote:close()
    retry(nil, nil, function()
      eq({}, socket_chans())
    end)
    command('bwipeout!')
    eq({}, notifications())
    eq('', api.nvim_get_vvar('errmsg'))
  end)

  it('keeps syncing after hiding and returning to the buffer', function()
    local path = open_lines({ 'one' })
    command('set hidden')
    command('enew')
    command('b#')
    feed('A more<Esc>')
    expect_synced(path, { 'one more' })
  end)

  it('keeps rejecting API calls from the remote while typing', function()
    local path = open_lines({ 'one' })
    on_remote(function()
      local rs = require('nvim.remotesync')
      local orig = rs._remote_edit
      rs._remote_edit = function(...)
        for _, chan in ipairs(vim.api.nvim_list_chans()) do
          if chan.mode == 'rpc' and chan.stream == 'socket' then
            local _, err = pcall(vim.rpcrequest, chan.id, 'nvim_command', 'let g:pwned = 1')
            _G.attack_err = err
          end
        end
        return orig(...)
      end
    end)

    feed('A typed<Esc>')
    expect_synced(path, { 'one typed' })
    eq(
      'Rejected API call from untrusted peer: nvim_command',
      on_remote(function()
        return _G.attack_err
      end)
    )
    eq(0, n.fn.exists('g:pwned'))
  end)
end)
