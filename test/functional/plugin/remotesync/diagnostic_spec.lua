-- Tests for showing the diagnostics of the remote in the local Nvim.

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local exec_lua_in = require('test.functional.testnvim.exec_lua')
local remotesync = require('test.functional.plugin.remotesync.testutil')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, retry = t.eq, t.retry
local api, command, exec_lua, feed = n.api, n.command, n.exec_lua, n.feed
local new_file, on_remote, open = remotesync.new_file, remotesync.on_remote, remotesync.open
local remote_lines, socket_chans, flush =
  remotesync.remote_lines, remotesync.socket_chans, remotesync.flush

describe('remotesync diagnostics', function()
  local remote --- @type test.Session
  local addr --- @type string
  local path --- @type string

  before_each(function()
    remote, addr = remotesync.start()
    path = new_file('one two\nthree\n')
  end)

  after_each(function()
    remote:close()
  end)

  --- Sets diagnostics on the remote, each with the given message at the start of the file.
  local function diagnose(...)
    on_remote(function(p, messages)
      local diagnostics = vim.tbl_map(function(message)
        return { lnum = 0, col = 0, message = message }
      end, messages)
      local ns = vim.api.nvim_create_namespace('test')
      vim.diagnostic.set(ns, vim.fn.bufadd(p), diagnostics)
    end, path, { ... })
  end

  --- @param session? test.Session By default the local Nvim.
  --- @return string[] messages Of the current buffer.
  local function shown(session)
    return exec_lua_in(session or n.get_session(), 2, function()
      return vim.tbl_map(function(d)
        return d.message
      end, vim.diagnostic.get(0))
    end)
  end

  --- @param messages string[]
  --- @param session? test.Session
  local function expect_shown(messages, session)
    retry(nil, nil, function()
      eq(messages, shown(session))
    end)
  end

  local function remote_watchers()
    return on_remote(function()
      return #vim.tbl_filter(function(a)
        return (a.group_name or ''):find('^nvim%.remotesync%.diagnostic%.') ~= nil
      end, vim.api.nvim_get_autocmds({ event = 'DiagnosticChanged' }))
    end)
  end

  --- @return integer count Of the times it was logged that there are no diagnostics.
  local function failures()
    return exec_lua(function()
      local file = vim.fs.joinpath(vim.fn.stdpath('log'), 'remotesync.log')
      if not vim.uv.fs_stat(file) then
        return 0
      end
      local _, count = table.concat(vim.fn.readfile(file), '\n'):gsub('no diagnostics or', '')
      return count
    end)
  end

  --- Checks that the file can still be edited and saved.
  local function expect_editing_works()
    feed('ggA+<Esc>')
    flush()
    eq(n.buf_lines(0), remote_lines(path))
    command('write')
    eq(table.concat(n.buf_lines(0), '\n') .. '\n', (t.read_file(path)))
  end

  it('shows those which are there already, in the same places, and follows changes', function()
    on_remote(function(p)
      local ns = vim.api.nvim_create_namespace('test')
      vim.diagnostic.set(ns, vim.fn.bufadd(p), {
        {
          lnum = 0,
          col = 4,
          end_col = 7,
          severity = vim.diagnostic.severity.WARN,
          message = 'first\n\tsecond line',
          source = 'linter',
          code = 'W1',
          _tags = { unnecessary = true },
        },
      })
    end, path)
    open(path)
    retry(nil, nil, function()
      eq(
        { { 0, 4, 0, 7, 2, 'first\n\tsecond line', 'linter', 'W1', { unnecessary = true } } },
        exec_lua(function()
          return vim.tbl_map(function(d)
            local tags = { unnecessary = d._tags.unnecessary or nil }
            return {
              d.lnum,
              d.col,
              d.end_lnum,
              d.end_col,
              d.severity,
              d.message,
              d.source,
              d.code,
              tags,
            }
          end, vim.diagnostic.get(0))
        end)
      )
    end)
    diagnose('new', 'other')
    expect_shown({ 'new', 'other' })
    diagnose()
    expect_shown({})
  end)

  it('removes them when the buffer is unloaded, and shows them again when read again', function()
    open(path)
    diagnose('bad')
    expect_shown({ 'bad' })
    local buf = api.nvim_get_current_buf()
    command('enew | bdelete ' .. buf)
    retry(nil, nil, function()
      eq(0, exec_lua('return #vim.diagnostic.get(...)', buf))
      eq(0, remote_watchers())
    end)
    command('buffer ' .. buf)
    expect_shown({ 'bad' })
    command('edit!')
    diagnose('worse')
    expect_shown({ 'worse' })
    eq(1, remote_watchers())
  end)

  it('removes them when the connection is lost, and shows them again after :write', function()
    open(path)
    diagnose('bad')
    expect_shown({ 'bad' })
    remotesync.cut()
    expect_shown({})
    command('write')
    expect_shown({ 'bad' })

    remote = remotesync.restart()
    expect_shown({})
    command('write!')
    diagnose('after the restart')
    expect_shown({ 'after the restart' })
  end)

  it('serves two local Nvims, and leaves nothing on the remote when they close', function()
    open(path)
    local other = n.new_session(true)
    exec_lua_in(other, 2, function(a, p)
      require('nvim.remotesync').open(a, p)
    end, addr, path)
    diagnose('bad')
    expect_shown({ 'bad' })
    expect_shown({ 'bad' }, other)

    other:close()
    retry(nil, nil, function()
      eq(1, remote_watchers())
    end)
    diagnose('still here')
    expect_shown({ 'still here' })

    command('bwipeout!')
    retry(nil, nil, function()
      eq(0, remote_watchers())
      eq({}, socket_chans())
      eq({}, socket_chans(remote))
    end)
    eq('', api.nvim_get_vvar('errmsg'))
  end)

  it('sends only the diagnostics of the buffer of the file, while it has its name', function()
    open(path)
    retry(nil, nil, function()
      eq(1, remote_watchers())
    end)
    local sent = on_remote(function(p, other)
      local count, notify = 0, vim.rpcnotify
      vim.rpcnotify = function(...)
        count = count + 1
        return notify(...)
      end
      local ns = vim.api.nvim_create_namespace('test')
      local diagnostics = { { lnum = 0, col = 0, message = 'bad' } }
      local counts = {}
      for _, buf in ipairs({ vim.fn.bufadd(other), vim.fn.bufnr(p) }) do
        vim.diagnostic.set(ns, buf, diagnostics)
        table.insert(counts, count)
      end
      vim.api.nvim_buf_set_name(vim.fn.bufnr(p), other .. '.renamed')
      vim.diagnostic.set(ns, vim.fn.bufnr(other .. '.renamed'), diagnostics)
      require('nvim.remotesync.diagnostic')._remote_watch('unknown id', 999)
      table.insert(counts, count)
      return counts
    end, path, new_file('other\n'))
    eq({ 0, 1, 1 }, sent)
  end)

  it('raises no error on the remote when the channel has closed just now', function()
    open(path)
    retry(nil, nil, function()
      eq(1, remote_watchers())
    end)
    local errmsg = on_remote(function(p)
      for _, chan in ipairs(vim.api.nvim_list_chans()) do
        if chan.stream == 'socket' then
          vim.fn.chanclose(chan.id)
        end
      end
      local ns = vim.api.nvim_create_namespace('test')
      vim.diagnostic.set(ns, vim.fn.bufnr(p), { { lnum = 0, col = 0, message = 'bad' } })
      return vim.v.errmsg
    end, path)
    eq('', errmsg)
  end)

  --- Makes a server in the remote Nvim, which answers the first bytes it gets with `bytes`, and
  --- closes the connection when more arrive.
  ---
  --- @param bytes string
  --- @return string addr
  local function fake_server(bytes)
    local fake = n.new_pipename()
    on_remote(function(a, b)
      local server = assert(vim.uv.new_pipe())
      local handles = { server }
      vim.api.nvim_create_autocmd('VimLeavePre', {
        callback = function()
          for _, handle in ipairs(handles) do
            if not handle:is_closing() then
              handle:close()
            end
          end
        end,
      })
      assert(server:bind(a))
      server:listen(1, function()
        local client = assert(vim.uv.new_pipe())
        table.insert(handles, client)
        server:accept(client)
        local answered = false
        client:read_start(function(_, chunk)
          if chunk and not answered then
            answered = true
            client:write(b)
          else
            _G.closed = true
            client:close()
          end
        end)
      end)
    end, fake, bytes)
    return fake
  end

  --- Connects the current buffer to a server, as after reading it over the channel `chan`.
  ---
  --- @param to string Address of the server.
  --- @param chan integer
  local function connect(to, chan)
    exec_lua(function(a, c)
      require('nvim.remotesync.diagnostic').attach(vim.api.nvim_get_current_buf(), a, c, 'id')
    end, to, chan)
  end

  --- @param ... any Messages, encoded one after another.
  --- @return string bytes
  local function encode(...)
    return exec_lua(function(messages)
      return table.concat(vim.tbl_map(vim.mpack.encode, messages))
    end, { ... })
  end

  local function diagnostics_message(message)
    return { 2, 'remotesync_diagnostics', { { { message = message } } } }
  end

  --- Records in `_G.seen` what is shown, and runs `cmd` after the first time.
  local function record(cmd)
    exec_lua(function(c)
      _G.seen = {}
      vim.api.nvim_create_autocmd('DiagnosticChanged', {
        callback = function()
          local messages = vim.tbl_map(function(d)
            return d.message
          end, vim.diagnostic.get(0))
          table.insert(_G.seen, table.concat(messages, ' '))
          if #_G.seen == 1 then
            vim.cmd(c)
          end
        end,
      })
    end, cmd or '')
  end

  it('shows only values of the right kind from a remote which sends anything', function()
    local huge = 2 ^ 60
    local bytes = encode({ 2, 'unknown', { {} } }, { 2, 'remotesync_diagnostics', { 'no list' } }, {
      2,
      'remotesync_diagnostics',
      {
        {
          'no table',
          { lnum = 'NaN', col = -5, end_lnum = huge, end_col = 'x', severity = 'x', message = 5 },
          {
            lnum = 0.5,
            col = huge,
            end_lnum = -huge,
            end_col = huge,
            severity = 99,
            message = 'a\0b\rc\27d\ne',
            source = 'so\27urce',
            code = { 'x' },
            _tags = 'x',
            user_data = { lsp = { relatedInformation = 5 } },
          },
          { lnum = 1000, col = 1000, end_lnum = 0, end_col = 0, message = 'far', code = 'NaN' },
          { lnum = 1, col = 4, end_lnum = 1, end_col = 1, message = 'back', code = '1.5' },
          { lnum = huge, col = 'Inf', end_lnum = 'Inf', end_col = 'Inf', message = 'endless' },
        },
      },
    })
    -- As floats. Nvim itself cannot send NaN without undefined behavior.
    bytes = bytes:gsub('\163NaN', '\203\127\248\0\0\0\0\0\0')
    bytes = bytes:gsub('\163Inf', '\203\127\240\0\0\0\0\0\0')
    exec_lua(function()
      vim.diagnostic.config({ virtual_text = true, virtual_lines = true, underline = true })
    end)
    command('edit ' .. path)
    connect(fake_server(bytes), 1)
    expect_shown({ '', 'a b c d\ne', 'far', 'back', 'endless' })
    eq(
      { {}, { 'so urce' } },
      exec_lua(function()
        return vim.tbl_map(function(d)
          return { d.source, d.code }
        end, vim.list_slice(vim.diagnostic.get(0), 1, 2))
      end)
    )
    exec_lua(function()
      for lnum = 0, 1 do
        vim.diagnostic.open_float({ scope = 'line', pos = lnum })
      end
      vim.diagnostic.jump({ count = 1 })
      vim.diagnostic.jump({ count = -1 })
      vim.diagnostic.setqflist()
      vim.diagnostic.setloclist()
    end)
    command('cclose | redraw')
    eq('', api.nvim_get_vvar('errmsg'))
  end)

  it('ignores messages which it does not expect', function()
    local before = failures()
    local nil_ = vim.NIL
    connect(
      fake_server(
        encode(
          1,
          { 1, 1, nil_, 5 },
          { 1, 1, nil_, { id = 'x' } },
          { 2, 'remotesync_diagnostics', 5 },
          diagnostics_message('shown'),
          { 2, 'other', { { { message = 'other' } } } }
        )
      ),
      1
    )
    expect_shown({ 'shown' })
    eq('', api.nvim_get_vvar('errmsg'))
    eq(before, failures())
  end)

  it('removes them when the second connection ends', function()
    record()
    connect(fake_server(encode(diagnostics_message('bad'), { 1, 1, vim.NIL, { id = 1 } })), 1)
    retry(nil, nil, function()
      eq({ 'bad', '' }, exec_lua('return _G.seen'))
    end)
  end)

  for _, case in ipairs({
    { 'the buffer is wiped out', 'bwipeout!' },
    {
      'the connection was replaced',
      "lua require('nvim.remotesync.diagnostic').attach(vim.fn.bufnr(), _G.unused, 2, 'id')",
    },
  }) do
    it('drops what arrives after ' .. case[1], function()
      command('edit ' .. new_file(''))
      record(case[2])
      local fake = fake_server(encode(diagnostics_message('first'), diagnostics_message('late')))
      exec_lua('_G.unused = ...', n.new_pipename())
      connect(fake, 1)
      retry(nil, nil, function()
        eq(true, #exec_lua('return _G.seen') > 0)
      end)
      eq('first', exec_lua('return _G.seen[1]'))
      eq(false, vim.list_contains(exec_lua('return _G.seen'), 'late'))
      eq('', api.nvim_get_vvar('errmsg'))
    end)
  end

  it('logs nothing about a connection which was replaced before it was made', function()
    local before = failures()
    local fake = fake_server(encode(diagnostics_message('shown')))
    exec_lua(function(a, b)
      local diagnostic = require('nvim.remotesync.diagnostic')
      local buf = vim.api.nvim_get_current_buf()
      diagnostic.attach(buf, a, 1, 'id')
      diagnostic.attach(buf, b, 2, 'id')
    end, n.new_pipename(), fake)
    expect_shown({ 'shown' })
    eq(before, failures())
  end)

  it('closes the connection if what arrives is not MessagePack', function()
    local before = failures()
    connect(fake_server('\193'), 1)
    retry(nil, nil, function()
      eq(
        true,
        on_remote(function()
          return _G.closed
        end)
      )
      eq(before + 1, failures())
    end)
  end)

  it('goes on editing and saving if the second connection cannot be made', function()
    local before = failures()
    open(path)
    connect(n.new_pipename(), 999)
    retry(nil, nil, function()
      eq(before + 1, failures())
    end)
    expect_editing_works()
  end)

  it('goes on editing and saving without them if the remote is older', function()
    on_remote(function()
      require('nvim.remotesync.diagnostic')._remote_watch = nil
    end)
    local before = failures()
    open(path)
    retry(nil, nil, function()
      eq(before + 1, failures())
      eq(1, #socket_chans(remote))
    end)
    diagnose('bad')
    expect_editing_works()
    eq({}, shown())
    eq(before + 1, failures())
  end)
end)
