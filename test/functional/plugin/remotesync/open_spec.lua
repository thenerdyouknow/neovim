-- Opening a remote file with require('nvim.remotesync').open().

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local util = require('test.functional.plugin.remotesync.testutil')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, neq, ok, retry = t.eq, t.neq, t.ok, t.retry
local api = n.api

describe('remotesync open', function()
  local env --- @type test.remotesync.Env
  local files --- @type string[]

  before_each(function()
    env = util.start()
    files = {}
  end)

  after_each(function()
    env:stop()
    vim.iter(files):each(os.remove)
  end)

  --- @param text? string Content of the new file. No file is created if nil.
  --- @param ext? string
  --- @return string path
  local function new_file(text, ext)
    local path = t.tmpname(false) .. (ext or '')
    if text then
      t.write_file(path, text, true)
    end
    table.insert(files, path)
    return path
  end

  local function state()
    return { bufs = api.nvim_list_bufs(), buf = api.nvim_get_current_buf() }
  end

  --- @param path string
  --- @param lines string[]
  local function expect_opened(path, lines)
    api.nvim_command('split | enew')
    local other_win = api.nvim_get_current_win()
    local other_buf = api.nvim_get_current_buf()
    api.nvim_command('wincmd p')
    local win = api.nvim_get_current_win()

    local buf = env:open(path)
    local function check()
      eq(lines, api.nvim_buf_get_lines(buf, 0, -1, true))
      eq(false, api.nvim_get_option_value('modified', { buf = buf }))
    end
    eq(win, api.nvim_get_current_win())
    eq(buf, api.nvim_get_current_buf())
    eq(other_buf, api.nvim_win_get_buf(other_win))
    eq('acwrite', api.nvim_get_option_value('buftype', { buf = buf }))
    eq('remotesync://' .. path, api.nvim_buf_get_name(buf))
    check()
    api.nvim_command('silent undo')
    check()
    api.nvim_command('only')
  end

  it('shows exactly the text of the remote file', function()
    for _, case in ipairs({
      { 'hello\n\n\tindented  \nlast\n', { 'hello', '', '\tindented  ', 'last' } },
      { '', { '' } },
      {
        'héllo wörld\n日本語 🎉👨‍👩‍👧\n',
        { 'héllo wörld', '日本語 🎉👨‍👩‍👧' },
      },
      -- The remote reads this as latin1.
      { 'a \128 \195( \255\n', { 'a \194\128 \195\131( \195\191' } },
    }) do
      expect_opened(new_file(case[1]), case[2])
    end
  end)

  it('keeps bytes of the remote buffer which are not valid UTF-8', function()
    local path = new_file('a \128 \195( \255\254\n')
    env:on_remote(function()
      api.nvim_command('edit ++enc=utf-8 ++bad=keep ' .. path)
      eq({ 'a \128 \195( \255\254' }, api.nvim_buf_get_lines(0, 0, -1, true))
    end)
    expect_opened(path, { 'a \128 \195( \255\254' })
  end)

  it('resolves a relative path on the remote', function()
    local path = new_file('relative\n')
    env:on_remote(function()
      api.nvim_set_current_dir(vim.fs.dirname(path))
    end)
    local buf = env:open(vim.fs.basename(path))
    eq('remotesync://' .. path, api.nvim_buf_get_name(buf))
    eq({ 'relative' }, env:local_lines())
  end)

  it('gives an empty buffer for a missing file, without creating it', function()
    local path = new_file()
    local buf = env:open(path)
    eq(buf, api.nvim_get_current_buf())
    eq({ '' }, env:local_lines())
    eq(false, api.nvim_get_option_value('modified', { buf = buf }))
    eq({}, env:messages())
    eq(nil, vim.uv.fs_stat(path))
  end)

  it("takes 'filetype' from the remote and applies local syntax and indent", function()
    api.nvim_command('filetype plugin indent on | syntax on')
    api.nvim_command('autocmd FileType python setlocal shiftwidth=7')
    -- "added": known through vim.filetype.add(). "autocmd": set by an autocommand, although the
    -- name says Lua.
    local added = new_file('x = 1\n', '.rsadded')
    local autocmd = new_file('x = 1\n', '.lua')
    env:on_remote(function()
      api.nvim_command('filetype on')
      n.exec_lua(function()
        vim.filetype.add({ extension = { rsadded = 'python' } })
      end)
      api.nvim_command('autocmd BufRead *.lua set filetype=python')
    end)

    for _, path in ipairs({ added, autocmd }) do
      local buf = env:open(path)
      eq('python', api.nvim_get_option_value('filetype', { buf = buf }))
      eq('python', api.nvim_get_option_value('syntax', { buf = buf }))
      eq('python', n.eval('b:current_syntax'))
      neq('', api.nvim_get_option_value('indentexpr', { buf = buf }))
      eq(7, api.nvim_get_option_value('shiftwidth', { buf = buf }))
    end
  end)

  --- Starts open() without waiting. Results of the callback are collected in `_G.results`.
  ---
  --- @param path string
  --- @param addr? string
  local function start_open(path, addr)
    n.exec_lua(function(a, p)
      _G.results = {}
      require('nvim.remotesync').open(a, p, function(err, buf)
        table.insert(_G.results, { type(err), buf or vim.NIL })
      end)
    end, addr or env.addr, path)
  end

  local function results()
    return n.exec_lua('return _G.results')
  end

  --- Waits for the callback, and checks that it got an error and nothing else changed.
  local function expect_error(before)
    retry(nil, nil, function()
      ok(#results() > 0, 'a callback call', results())
    end)
    eq({ { 'string', vim.NIL } }, results())
    eq(before, state())
  end

  --- Checks that opening works, and that the earlier callback was not called again.
  local function expect_still_works()
    local first = results()
    local path = new_file('still works\n')
    env:set_link({ delay = 0, refuse = false, frozen = false })
    env:open(path)
    eq({ 'still works' }, env:local_lines())
    eq(first, results())
  end

  it('reports an error when nothing listens at the address', function()
    local before = state()
    start_open(new_file('text\n'), n.new_pipename())
    expect_error(before)
    expect_still_works()
  end)

  it('reports an error when the connection is refused', function()
    env:set_link({ refuse = true })
    local before = state()
    start_open(new_file('text\n'))
    expect_error(before)
    expect_still_works()
  end)

  it('reports an error when the connection is cut before the remote got anything', function()
    env:set_link({ frozen = true })
    local before = state()
    start_open(new_file('text\n'))
    retry(nil, nil, function()
      neq(0, env:in_transit())
    end)
    eq({}, results())
    env:cut_link()
    expect_error(before)
    expect_still_works()
  end)

  it('reports an error when the connection is cut while the text is on its way', function()
    local path = new_file('text\n')
    env:set_link({ delay = 500 })
    local before = state()
    start_open(path)
    retry(nil, nil, function()
      env:on_remote(function()
        neq(-1, n.fn.bufnr(path))
      end)
    end)
    eq({}, results())
    env:cut_link()
    expect_error(before)
    expect_still_works()
  end)

  it('shows one message on failure when there is no callback', function()
    env:set_link({ refuse = true })
    local before = state()
    n.exec_lua(function(a, p)
      require('nvim.remotesync').open(a, p)
    end, env.addr, new_file('text\n'))
    env:expect_message('^remotesync: ')
    eq(before, state())
    env:set_link({ refuse = false })
    env:open(new_file('text\n'))
    eq({}, env:messages())
  end)

  it('runs no code which the remote sends', function()
    local addr = n.new_pipename()
    env:on_remote(function()
      n.exec_lua(function(a)
        local server = assert(vim.uv.new_pipe())
        assert(server:bind(a))
        server:listen(1, function()
          local client = assert(vim.uv.new_pipe())
          server:accept(client)
          client:read_start(function(_, data)
            if not data or _G.answered then
              return
            end
            _G.answered = true
            local out = {}
            for _, msg in ipairs({
              { 0, 1000, 'nvim_exec_lua', { 'vim.g.pwned = 1', {} } },
              { 0, 1001, 'nvim_command', { 'let g:pwned = 2' } },
              { 2, 'nvim_exec_lua', { 'vim.g.pwned = 3', {} } },
              { 2, 'nvim_command', { 'let g:pwned = 4' } },
              { 2, 'no_such_notification', { 'vim.g.pwned = 5' } },
            }) do
              table.insert(out, vim.mpack.encode(msg))
            end
            -- Closing afterwards makes open() fail, which shows that all of it was handled.
            client:write(table.concat(out), function()
              client:close()
            end)
          end)
        end)
      end, addr)
    end)

    local before = state()
    start_open(new_file('text\n'), addr)
    expect_error(before)
    env:on_remote(function()
      eq(true, n.exec_lua('return _G.answered'))
    end)
    n.poke_eventloop()
    eq(0, n.fn.exists('g:pwned'))
    expect_still_works()
  end)

  it('opens a file which has a swap file, without leaving the remote waiting', function()
    local path = new_file('swapped\n')
    local swapdir = t.tmpname(false)
    n.mkdir_p(swapdir)
    local function enable_swap()
      api.nvim_set_option_value('directory', swapdir .. '//', {})
      api.nvim_set_option_value('swapfile', true, {})
    end

    local other = n.new_session(true)
    n.set_session(other)
    enable_swap()
    api.nvim_command('edit ' .. path)
    api.nvim_command('preserve')
    local swapfile = n.fn.swapname('')
    n.set_session(env.near)
    ok(vim.uv.fs_stat(swapfile) ~= nil, 'a swap file', swapfile)

    env:on_remote(function()
      enable_swap()
      -- Without the default handler only the plugin can answer the swap file question.
      api.nvim_command('autocmd! nvim.swapfile')
    end)
    env:open(path)
    eq({ 'swapped' }, env:local_lines())
    env:on_remote(function()
      eq(false, api.nvim_get_mode().blocking)
      eq(2, n.eval('1 + 1'))
    end)

    other:close()
    n.rmdir(swapdir)
  end)
end)
