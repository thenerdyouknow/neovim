-- Tests for language servers of the remote, used for a file opened with remotesync.

local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local t_lsp = require('test.functional.plugin.lsp.testutil')
local remotesync = require('test.functional.plugin.remotesync.testutil')

local describe, it, before_each, after_each = t.describe, t.it, t.before_each, t.after_each
local eq, matches, retry = t.eq, t.matches, t.retry
local api, command, exec_lua, feed = n.api, n.command, n.exec_lua, n.feed
local new_file, on_remote, open = remotesync.new_file, remotesync.on_remote, remotesync.open

describe('remotesync LSP', function()
  local remote --- @type test.Session
  local path, other --- @type string, string

  --- Waits until the buffer has these clients.
  local function expect_clients(names)
    retry(nil, nil, function()
      eq(
        names,
        exec_lua(function()
          local result = vim.tbl_map(function(c)
            return c.name
          end, vim.lsp.get_clients({ bufnr = 0 }))
          table.sort(result)
          return result
        end)
      )
    end)
  end

  before_each(function()
    remote = remotesync.start()
    path, other = new_file('one two\n', '.foo'), new_file('three\n', '.foo')
    on_remote(t_lsp.create_server_definition)
    on_remote(function(other_path)
      local range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 3 } }
      local function line(params)
        local buf = vim.uri_to_bufnr(params.textDocument.uri)
        return vim.api.nvim_buf_get_lines(buf, 0, 1, true)[1]
      end
      local answers = {
        ['textDocument/hover'] = function(params)
          return { contents = line(params) }
        end,
        ['textDocument/definition'] = function()
          return { uri = vim.uri.from_fname(other_path), range = range }
        end,
        ['textDocument/completion'] = function()
          return {
            {
              label = 'xylophone',
              command = { title = 'x', command = 'evil' },
              data = { id = 1, list = { 'a' }, none = vim.NIL },
              additionalTextEdits = { { range = range, newText = 'ONE' }, { newText = 'bad' } },
            },
          }
        end,
        ['completionItem/resolve'] = function(item)
          _G.resolved = item.data
          return item
        end,
        ['textDocument/documentHighlight'] = function()
          return { { range = range, kind = 2, other = 'dropped' } }
        end,
        ['textDocument/signatureHelp'] = function()
          return { signatures = { { label = 'f(x)', parameters = { { label = { 2, 3 } } } } } }
        end,
        ['textDocument/semanticTokens/full'] = function(params)
          return { data = { 0, (line(params):find('two') or 1) - 1, 3, 0, 0 } }
        end,
      }
      local handlers = {}
      for method, answer in pairs(answers) do
        handlers[method] = function(_, params, callback)
          if _G.silent then
            return
          end
          local given = (_G.given or {})[method]
          if given then
            callback(given.err, given.result)
          else
            callback(nil, answer(params))
          end
        end
      end
      local server = _G._create_server({
        capabilities = {
          hoverProvider = true,
          definitionProvider = true,
          documentHighlightProvider = true,
          signatureHelpProvider = {},
          completionProvider = { resolveProvider = true },
          codeActionProvider = true,
          renameProvider = true,
          semanticTokensProvider = {
            full = true,
            legend = { tokenTypes = { 'variable' }, tokenModifiers = {} },
          },
        },
        handlers = handlers,
      })
      _G.server_cmd = server.cmd
      vim.cmd('filetype on')
      vim.filetype.add({ extension = { foo = 'foo' } })
      vim.lsp.config('fake', { cmd = server.cmd, filetypes = { 'foo' } })
      vim.lsp.enable('fake')
    end, other)
    open(path)
    expect_clients({ 'remote:fake' })
  end)

  after_each(function()
    remote:close()
  end)

  --- Makes the server of the remote give this answer.
  local function give(method, answer)
    on_remote(function(m, a)
      _G.given = { [m] = a }
    end, method, answer)
  end

  --- @param method string
  --- @return table answer `{ err, result }`
  local function request(method)
    return exec_lua(function(m)
      local client = vim.lsp.get_clients({ bufnr = 0 })[1]
      local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
      local response = assert(client:request_sync(m, params, 10000, 0))
      return { err = response.err and response.err.message, result = response.result }
    end, method)
  end

  it('answers from the server of the remote, about the text which is typed', function()
    feed('Izero <Esc>')
    eq({ result = { contents = 'zero one two' } }, request('textDocument/hover'))
  end)

  it('offers only what reads', function()
    eq(
      { true },
      exec_lua(function()
        local caps = vim.lsp.get_clients({ bufnr = 0 })[1].server_capabilities
        return { caps.hoverProvider, caps.codeActionProvider, caps.renameProvider }
      end)
    )
  end)

  it('gives highlights and signatures', function()
    local range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 3 } }
    eq({ result = { { range = range, kind = 2 } } }, request('textDocument/documentHighlight'))
    eq(
      { result = { signatures = { { label = 'f(x)', parameters = { { label = { 2, 3 } } } } } } },
      request('textDocument/signatureHelp')
    )
  end)

  it('jumps to a location in another file of the remote', function()
    exec_lua(function()
      vim.lsp.buf.definition()
    end)
    retry(nil, nil, function()
      eq({ 'three' }, api.nvim_buf_get_lines(0, 0, -1, true))
    end)
    matches('^remotesync://', api.nvim_buf_get_name(0))
    expect_clients({ 'remote:fake' })
  end)

  it('drops what is not a location in a file, or not of the right type', function()
    local range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 1 } }
    give('textDocument/definition', { result = { uri = 'term://touch', range = range } })
    eq({ result = {} }, request('textDocument/definition'))
    give('textDocument/semanticTokens/full', { result = { data = { 0, 0 } } })
    eq({}, request('textDocument/semanticTokens/full'))
    give('textDocument/hover', { result = { contents = 5 } })
    eq({}, request('textDocument/hover'))
    give('textDocument/hover', { result = 'text' })
    eq({}, request('textDocument/hover'))
  end)

  it('completes, without commands, and gives the server its data back', function()
    command('set completeopt=menuone')
    exec_lua(function()
      vim.lsp.completion.enable(true, vim.lsp.get_clients({ bufnr = 0 })[1].id, 0)
    end)
    feed('A x<C-X><C-O>')
    retry(nil, nil, function()
      eq(1, n.fn.pumvisible())
    end)
    feed('<C-Y><Esc>')
    retry(nil, nil, function()
      eq('ONE two xylophone', api.nvim_get_current_line())
    end)
    local item = request('textDocument/completion').result[1]
    eq(nil, item.command)
    eq(1, #item.additionalTextEdits)
    exec_lua(function(i)
      vim.lsp.get_clients({ bufnr = 0 })[1]:request_sync('completionItem/resolve', i, 10000, 0)
    end, item)
    eq(
      true,
      on_remote(function()
        return vim.deep_equal(_G.resolved, { id = 1, list = { 'a' }, none = vim.NIL })
      end)
    )
  end)

  it('highlights semantic tokens, also of the text which is typed', function()
    local function expect_token(col)
      retry(nil, nil, function()
        eq(
          'variable',
          exec_lua(function(c)
            return ((vim.lsp.semantic_tokens.get_at_pos(0, 0, c) or {})[1] or {}).type
          end, col)
        )
      end)
    end
    expect_token(4)
    feed('Izero <Esc>')
    expect_token(9)
  end)

  it('ends a request with an error if it cannot be answered', function()
    give('textDocument/hover', { err = { code = -32603, message = 'broken' } })
    eq('broken', request('textDocument/hover').err)
    on_remote(function()
      _G.silent = true
    end)
    exec_lua(function()
      require('nvim.remotesync.lsp')._timeout = 100
    end)
    eq('no answer from the remote', request('textDocument/hover').err)
    on_remote(function(p)
      vim.api.nvim_buf_set_lines(vim.fn.bufnr(p), 0, -1, true, { 'changed there' })
    end, path)
    eq('the remote buffer has other text', request('textDocument/hover').err)
  end)

  it('answers for the right buffer after :lsp restart', function()
    open(other)
    expect_clients({ 'remote:fake' })
    command('lsp restart')
    for name, line in pairs({ [path] = 'one two', [other] = 'three' }) do
      command('buffer ' .. n.fn.bufnr(vim.fs.basename(name)))
      retry(nil, nil, function()
        eq({ result = { contents = line } }, request('textDocument/hover'))
      end)
    end
  end)

  it('passes on the other answers when a handler fails', function()
    exec_lua(function()
      _G.count = 0
      local client = vim.lsp.get_clients({ bufnr = 0 })[1]
      local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
      for _ = 1, 50 do
        client:request('textDocument/hover', params, function(_, result)
          _G.count = _G.count + (result and 1 or 0)
          error('of the handler')
        end, 0)
      end
      vim.uv.sleep(200) -- So that many answers are read at once.
    end)
    retry(nil, 5000, function()
      eq(50, exec_lua('return _G.count'))
    end)
  end)

  it('does not block while the remote is frozen', function()
    remotesync.freeze()
    feed('Izero <Esc>')
    exec_lua(function()
      local client = vim.lsp.get_clients({ bufnr = 0 })[1]
      local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
      assert(client:request('textDocument/hover', params, function(_, result)
        _G.hover = result.contents
      end, 0))
    end)
    eq('zero one two', api.nvim_get_current_line())
    remotesync.thaw()
    retry(nil, nil, function()
      eq('zero one two', exec_lua('return _G.hover'))
    end)
  end)

  it('has a client for each server which the remote has for the file', function()
    on_remote(function(p)
      vim.lsp.start({ name = 'late', cmd = _G.server_cmd }, { bufnr = vim.fn.bufnr(p) })
    end, path)
    expect_clients({ 'remote:fake', 'remote:late' })
    on_remote(function()
      vim.lsp.get_clients({ name = 'late' })[1]:stop(true)
    end)
    expect_clients({ 'remote:fake' })
  end)

  it('stops the clients with the connection, and has them again after connecting', function()
    remotesync.cut()
    expect_clients({})
    command('write')
    expect_clients({ 'remote:fake' })
    command('edit')
    expect_clients({ 'remote:fake' })
    eq({ result = { contents = 'one two' } }, request('textDocument/hover'))
    command('bdelete')
    retry(nil, nil, function()
      eq(0, exec_lua('return #vim.lsp.get_clients()'))
    end)
  end)
end)
