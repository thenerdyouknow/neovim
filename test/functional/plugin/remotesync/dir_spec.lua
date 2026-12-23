-- Tests for directories of the remote, and for remote names without open().

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local remotesync = require('test.functional.plugin.remotesync.testutil')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, matches, retry, finally = t.eq, t.matches, t.retry, t.finally
local api, command, feed = n.api, n.command, n.feed
local on_remote, open, socket_chans = remotesync.on_remote, remotesync.open, remotesync.socket_chans

describe('remotesync directory', function()
  local remote --- @type test.Session
  local addr --- @type string
  local root --- @type string Holds "sub/b.txt", "a.txt" and "c.txt".

  before_each(function()
    remote, addr = remotesync.start(true)
    local tmp = t.tmpname(false)
    t.mkdir(tmp)
    -- As the remote writes it: without links, and with "/" on every system.
    root = on_remote(function(p)
      return vim.fs.normalize(assert(vim.uv.fs_realpath(p)))
    end, tmp)
    t.mkdir(root .. '/sub')
    t.write_file(root .. '/sub/b.txt', 'bee\n')
    t.write_file(root .. '/a.txt', 'ay\n')
    t.write_file(root .. '/c.txt', 'cee\n')
  end)

  after_each(function()
    remote:close()
    n.rmdir(root)
  end)

  --- @param path string
  --- @return string name
  local function name_of(path)
    local encoded = n.exec_lua('return vim.uri.encode(..., "rfc2396")', addr)
    return ('remotesync://%s/%s'):format(encoded, path)
  end

  --- @param path string
  --- @param cmd? string
  local function edit(path, cmd)
    n.exec_lua(function(c, name)
      vim.cmd[c]({ args = { name }, magic = { file = false } })
    end, cmd or 'edit', name_of(path))
  end

  --- Gets the path of the current buffer on the remote, with "/" on every system.
  local function path()
    local name = api.nvim_buf_get_name(0)
    local server = name_of('')
    eq(server, name:sub(1, #server))
    return (name:sub(#server + 1):gsub('\\', '/'))
  end

  local function lines()
    return n.buf_lines(0)
  end

  local function cursor_line()
    return api.nvim_get_current_line()
  end

  --- Gets the paths of the listed buffers, after the server part.
  local function listed()
    return n.exec_lua(function(prefix)
      return vim
        .iter(vim.api.nvim_list_bufs())
        :filter(function(buf)
          return vim.bo[buf].buflisted
        end)
        :map(function(buf)
          return (vim.api.nvim_buf_get_name(buf):sub(#prefix + 1):gsub('\\', '/'))
        end)
        :totable()
    end, name_of(''))
  end

  --- Moves the cursor to the line of an entry and presses a key there.
  local function press(entry, key)
    n.exec_lua(function(e)
      assert(vim.fn.search([[\C\V\^]] .. e .. [[\$]], 'cw') > 0, 'no entry ' .. e)
    end, entry)
    feed(key or '<CR>')
  end

  local function expect_no_connection()
    retry(nil, nil, function()
      eq({}, socket_chans())
    end)
  end

  --- Gets the last message, and forgets the messages.
  local function last_message()
    local message = n.exec_capture('1messages')
    command('messages clear')
    return message
  end

  it('lists directories first with :edit, without leaving a connection', function()
    command('autocmd FileType directory let g:seen = 1')
    edit(root .. '/')
    eq({ 'sub/', 'a.txt', 'c.txt' }, lines())
    eq(root .. '/', path())
    eq('directory', api.nvim_get_option_value('filetype', {}))
    eq(1, api.nvim_get_var('seen'))
    eq(false, api.nvim_get_option_value('modifiable', {}))
    eq(false, api.nvim_get_option_value('buflisted', {}))
    -- A file explorer may move the listing to another window later, so it must outlive its window.
    eq('', api.nvim_get_option_value('bufhidden', {}))
    expect_no_connection()
  end)

  it('lists with open() from an autocommand without "nested"', function()
    command(('autocmd User X lua require("nvim.remotesync").open(%q, %q)'):format(addr, root))
    command('doautocmd User X')
    eq({ 'sub/', 'a.txt', 'c.txt' }, lines())
  end)

  it('lists a directory whose typed name does not end in "/"', function()
    edit(root)
    eq({ 'sub/', 'a.txt', 'c.txt' }, lines())
    eq(false, api.nvim_get_option_value('buflisted', {}))
    press('sub/')
    eq(root .. '/sub/', path())
    feed('-')
    eq(root .. '/', path())
    eq('sub/', cursor_line())
    expect_no_connection()
  end)

  it('keeps the count of "-" in a listing whose typed name does not end in "/"', function()
    edit(root .. '/sub')
    feed('2-')
    eq(vim.fs.dirname(root) .. '/', path())
  end)

  it('keeps a listing whose typed name does not end in "/" when :edit fails', function()
    edit(root)
    remote:close()
    n.exec_lua('pcall(vim.cmd.edit)')
    eq('nowrite', api.nvim_get_option_value('buftype', {}))
    remote = remotesync.restart()
  end)

  it('lists "~" and a path relative to the cwd of the remote with open()', function()
    remote:request('nvim_set_current_dir', root)
    eq(api.nvim_get_current_buf(), open('sub'))
    eq({ 'b.txt' }, lines())
    eq(root .. '/sub/', path())
    on_remote(function(p)
      vim.env.HOME = p
    end, root)
    open('~')
    eq({ 'sub/', 'a.txt', 'c.txt' }, lines())
    eq(root .. '/', path())
    matches('not a readable file', t.pcall_err(open, ''))
    expect_no_connection()
  end)

  it('opens directories and files with Enter, and the parent with "-"', function()
    local cwd = n.fn.getcwd()
    edit(root .. '/')
    press('sub/')
    eq({ 'b.txt' }, lines())
    feed('-')
    eq(root .. '/', path())
    eq('sub/', cursor_line())
    press('a.txt')
    eq({ 'ay' }, lines())
    eq(root .. '/a.txt', path())
    command('write')
    eq(cwd, n.fn.getcwd())
  end)

  it('goes up with "-", with the cursor on the file or directory which it left', function()
    t.mkdir(root .. '/aaa')
    -- A backslash is a plain character of a name, except on Windows.
    local file = t.is_os('win') and 'z.txt' or 'z\\a.txt'
    t.write_file(root .. '/sub/' .. file, '')
    open(root .. '/sub/' .. file)
    feed('-')
    eq(root .. '/sub/', path())
    eq(file, cursor_line())
    feed('-')
    eq(root .. '/', path())
    eq('sub/', cursor_line())
  end)

  it('opens a file whose name ends in a backslash', function()
    t.skip(t.is_os('win'), 'a separator on Windows')
    t.write_file(root .. '/x\\', 'ex\n')
    open(root .. '/x\\')
    eq({ 'ex' }, lines())
  end)

  it('does nothing with "-" in a name without a path', function()
    n.exec_lua('pcall(vim.cmd.edit, "remotesync://address")')
    command('messages clear')
    feed('-')
    eq('remotesync://address', api.nvim_buf_get_name(0))
    eq('', n.exec_capture('messages'))
  end)

  it('respects user mappings of "-" and <Plug>(nvim-dir-up) in a remote file', function()
    command('nmap _ <Plug>(nvim-dir-up)')
    command('nnoremap - iminus <Esc>')
    open(root .. '/c.txt')
    feed('-')
    eq({ 'minus cee' }, lines())
    feed('_')
    eq(root .. '/', path())
    eq('c.txt', cursor_line())
  end)

  it('says why "-" cannot leave a modified file with \'nohidden\'', function()
    command('set nohidden')
    open(root .. '/c.txt')
    feed('iX<Esc>-')
    matches('^E37:[^\n]*$', last_message())
    matches('cannot open [^\n]*E37', t.pcall_err(open, root))
    eq(root .. '/c.txt', path())
  end)

  it('leaves only opened files in the buffer list, and CTRL-^ goes to the last one', function()
    edit(root .. '/')
    press('a.txt')
    feed('-')
    press('sub/')
    press('b.txt')
    eq({ root .. '/a.txt', root .. '/sub/b.txt' }, listed())
    feed('<C-^>')
    eq(root .. '/a.txt', path())
    feed('-')
    press('sub/')
    feed('<C-^>')
    eq(root .. '/a.txt', path())
  end)

  it('goes to the buffer of a file which is opened from a listing again', function()
    edit(root .. '/')
    press('a.txt')
    local buf = api.nvim_get_current_buf()
    feed('iX<Esc>-')
    press('a.txt')
    eq(buf, api.nvim_get_current_buf())
    eq({ 'Xay' }, lines())
    remotesync.flush()
    eq({ 'Xay' }, remotesync.remote_lines(root .. '/a.txt'))
    retry(nil, nil, function()
      eq(1, #socket_chans())
    end)
    eq('', n.exec_capture('messages'))
  end)

  it('lists a directory anew when Enter, "-" or open() goes to it again', function()
    edit(root .. '/')
    press('sub/')
    t.write_file(root .. '/new.txt', '')
    t.write_file(root .. '/sub/new.txt', '')
    feed('-')
    eq({ 'sub/', 'a.txt', 'c.txt', 'new.txt' }, lines())
    eq('sub/', cursor_line())
    press('sub/')
    eq({ 'b.txt', 'new.txt' }, lines())
    t.write_file(root .. '/sub/newer.txt', '')
    local buf = api.nvim_get_current_buf()
    eq(buf, open(root .. '/sub'))
    eq({ 'b.txt', 'new.txt', 'newer.txt' }, lines())
    eq(false, api.nvim_get_option_value('buflisted', {}))
    expect_no_connection()
  end)

  it('does not list into a buffer with text which has the name of a listing', function()
    command('file ' .. n.fn.fnameescape(name_of(root .. '/')))
    feed('imine<Esc>')
    command('enew!')
    local buf = open(root)
    eq({ 'mine' }, lines())
    eq(buf, api.nvim_get_current_buf())
    expect_no_connection()
  end)

  it('opens an entry in a split with "a" and "o", as a local listing does', function()
    edit(root .. '/')
    local win = api.nvim_get_current_win()
    press('a.txt', 'o')
    press('sub/', 'a')
    eq(3, #api.nvim_tabpage_list_wins(0))
    eq(win, api.nvim_get_current_win())
    eq(root .. '/', path())
    local shown = n.exec_lua(function()
      return vim.tbl_map(vim.api.nvim_buf_get_name, vim.fn.tabpagebuflist())
    end)
    table.sort(shown)
    eq({ name_of(root .. '/'), name_of(root .. '/a.txt'), name_of(root .. '/sub/') }, shown)
  end)

  it('lists once when open() or "-" goes to the current listing', function()
    on_remote(function()
      local module = require('nvim.remotesync.dir')
      local list = module._remote_list
      _G.listed = 0
      module._remote_list = function(p)
        _G.listed = _G.listed + 1
        return list(p)
      end
    end)
    local function count()
      return on_remote(function()
        return _G.listed
      end)
    end
    open('/')
    eq(1, count())
    open('/')
    eq(2, count())
    -- The parent of "/" is "/".
    feed('-')
    api.nvim_get_current_buf() -- Waits for the key.
    eq(3, count())
  end)

  it('opens entries with Enter with --noplugin', function()
    n.clear({ args = { '--noplugin' } })
    open(root)
    press('sub/')
    eq({ 'b.txt' }, lines())
  end)

  it('does not source a plugin file of the user which has the name of its own', function()
    local config = root .. '/sub/config'
    t.mkdir(config)
    t.mkdir(config .. '/plugin')
    t.write_file(config .. '/plugin/remotesync.lua', 'vim.g.users_plugin = true')
    n.clear({ args = { '--noplugin' } })
    n.exec_lua('vim.opt.runtimepath:prepend(...)', config)
    open(root .. '/a.txt')
    eq(0, n.fn.exists('g:users_plugin'))
    eq({ 'ay' }, lines())
  end)

  it('reads the directory again with "R" and :edit', function()
    edit(root .. '/')
    t.write_file(root .. '/b.txt', '')
    feed('R')
    eq({ 'sub/', 'a.txt', 'b.txt', 'c.txt' }, lines())
    t.write_file(root .. '/d.txt', '')
    command('edit')
    eq({ 'sub/', 'a.txt', 'b.txt', 'c.txt', 'd.txt' }, lines())
    eq(false, api.nvim_get_option_value('buflisted', {}))
    on_remote(function()
      local module = require('nvim.remotesync.dir')
      local list = module._remote_list
      module._remote_list = function(p)
        _G.listed = (_G.listed or 0) + 1
        return list(p)
      end
    end)
    command('edit')
    eq(
      1,
      on_remote(function()
        return _G.listed
      end)
    )
    expect_no_connection()
  end)

  it('opens a directory and a file which are given on the command line', function()
    local names = { name_of(root .. '/'), name_of(root .. '/a.txt') }
    n.clear({ args_rm = { '-u' }, args = { '--clean', names[1] } })
    eq({ 'sub/', 'a.txt', 'c.txt' }, lines())
    press('sub/')
    eq({ 'b.txt' }, lines())
    n.clear({ args_rm = { '-u' }, args = { '--clean', names[2] } })
    eq({ 'ay' }, lines())
    eq('text', api.nvim_get_option_value('filetype', {}))
    command('write')
  end)

  --- Makes the remote answer a listing with `code`.
  local function answer_listing(code, ...)
    on_remote(function(c, ...)
      local answer, args = assert(loadstring(c)), { ... }
      require('nvim.remotesync.dir')._remote_list = function()
        return answer(unpack(args))
      end
    end, code, ...)
  end

  it('does not show names which are not those of one entry', function()
    answer_listing([[
      local entries = {}
      local names = { '', '.', '..', 'a/b', '/etc', 'x\ny', 'x\27y', 'x\ry', 'x`y', 'ok' }
      for _, name in ipairs(names) do
        entries[#entries + 1] = { name = name, dir = false }
      end
      return entries
    ]])
    edit(root .. '/')
    eq({ 'ok' }, lines())
  end)

  it('refuses a malformed listing', function()
    for _, answer in ipairs({
      'return 1',
      'return { 1 }',
      'return { { name = 1, dir = true } }',
      'return { { name = "a", dir = 1 } }',
    }) do
      answer_listing(answer)
      matches('dir: cannot open [^\n]*: malformed answer', t.pcall_err(edit, root .. '/'))
      eq({ '' }, lines())
      command('bwipeout')
    end
    expect_no_connection()
  end)

  it('refuses the path of a directory with a control character', function()
    on_remote(function()
      require('nvim.remotesync')._remote_open = function()
        return { path = '/x\n/' }
      end
    end)
    matches('not a valid path', t.pcall_err(open, root))
    expect_no_connection()
  end)

  it('says why a directory cannot be read, and reads it when it can', function()
    t.skip(t.is_os('win'), 'no permissions to take away')
    t.skip(vim.uv.getuid() == 0, 'root ignores directory permissions')
    assert(vim.uv.fs_chmod(root .. '/sub', 0))
    finally(function()
      vim.uv.fs_chmod(root .. '/sub', 448)
    end)
    matches(
      'cannot open [^\n]*/sub on [^\n]*: not a readable directory$',
      t.pcall_err(open, root .. '/sub')
    )
    eq({ '' }, lines())
    eq('', api.nvim_buf_get_name(0))
    edit(root .. '/')
    press('sub/')
    matches('^dir: cannot open [^\n]*/sub/ on [^\n]*permission denied[^\n]*$', last_message())
    eq({ '' }, lines())
    feed('-')
    eq('sub/', cursor_line())
    assert(vim.uv.fs_chmod(root .. '/sub', 448))
    press('sub/')
    eq({ 'b.txt' }, lines())
    expect_no_connection()
  end)

  it('says in one line that the connection failed, and keeps a listing', function()
    edit(root .. '/')
    remote:close()
    press('sub/')
    matches('^dir: cannot open [^\n]*/sub/ on [^\n]*connection[^\n]*$', last_message())
    feed('-')
    matches('^dir: cannot open [^\n]*connection[^\n]*$', last_message())
    eq({ 'sub/', 'a.txt', 'c.txt' }, lines())
    -- Asked once, so one line.
    n.exec_lua('pcall(vim.cmd.edit)')
    matches('^dir: cannot open [^\n]*connection[^\n]*$', last_message())
    remote = remotesync.restart()
  end)

  it('keeps the text of a remote file which :edit! finds to be a directory', function()
    edit(root .. '/c.txt')
    feed('iX<Esc>')
    on_remote(function(p)
      assert(os.remove(p))
      assert(vim.uv.fs_mkdir(p, 448))
    end, root .. '/c.txt')
    n.exec_lua('pcall(vim.cmd.edit, { bang = true })')
    eq({ 'Xcee' }, lines())
    -- Coming back to the buffer can have added another one.
    matches('not a readable file', n.exec_capture('messages'))
    on_remote(function(p)
      require('nvim.remotesync')._remote_open = function()
        return { path = p .. '/' }
      end
    end, root .. '/c.txt')
    n.exec_lua('pcall(vim.cmd.edit, { bang = true })')
    eq({ 'Xcee' }, lines())
    eq(true, api.nvim_get_option_value('modified', {}))
    matches('malformed answer', n.exec_capture('messages'))
  end)
end)
