--- Language servers of the remote, used for a remote file. The remote's Nvim stays their client.
--- Here there is an LSP client for each, without a process, which forwards a fixed list of requests
--- which only read. They go over the connection of the edits, after those, and the answers come
--- over the second connection of |nvim.remotesync.diagnostic|.
---
--- The remote is not trusted: only the fields named here are taken from it, with these types. So it
--- cannot send a command, and a location can only name a file of the same remote.

local api = vim.api
local nvim_on = require('vim._core.util').nvim_on
local errors = vim.lsp.protocol.ErrorCodes

local M = {}

--- Time limit for an answer, in milliseconds. Tests shorten it.
M._timeout = 10000

local request_code = "require('nvim.remotesync.lsp')._remote_request(...)"

-- A check returns what may be used of a value, or nil. `to_name` turns a path on the remote into the
-- name of its buffer here.

--- @alias nvim.remotesync.lsp.Check fun(value: any, to_name: (fun(path: string): string)?): any

--- @param name type
--- @return nvim.remotesync.lsp.Check
local function of_type(name)
  return function(value)
    if type(value) == name then
      return value
    end
  end
end

local text, flag = of_type('string'), of_type('boolean')

--- A position, a count or an enum.
local function uint(value)
  if type(value) == 'number' and value >= 0 and value < 2 ^ 31 and value % 1 == 0 then
    return value
  end
end

--- @param check nvim.remotesync.lsp.Check
--- @return nvim.remotesync.lsp.Check # Of a list. Leaves out the items which fail.
local function list(check)
  return function(value, to_name)
    if type(value) == 'table' then
      local result = {}
      for _, item in ipairs(value) do
        result[#result + 1] = check(item, to_name)
      end
      return result
    end
  end
end

--- @param required table<string, nvim.remotesync.lsp.Check>
--- @param optional? table<string, nvim.remotesync.lsp.Check>
--- @return nvim.remotesync.lsp.Check
local function object(required, optional)
  return function(value, to_name)
    if type(value) ~= 'table' then
      return
    end
    local result = {}
    for key, check in pairs(required) do
      result[key] = check(value[key], to_name)
      if result[key] == nil then
        return
      end
    end
    for key, check in pairs(optional or {}) do
      result[key] = check(value[key], to_name)
    end
    return result
  end
end

--- @param ... nvim.remotesync.lsp.Check
--- @return nvim.remotesync.lsp.Check # The first which passes.
local function either(...)
  local checks = { ... }
  return function(value, to_name)
    for _, check in ipairs(checks) do
      local result = check(value, to_name)
      if result ~= nil then
        return result
      end
    end
  end
end

--- Turns the URI of a file on the remote into the name of its buffer here.
local function uri(value, to_name)
  if type(value) == 'string' and value:find('^file://') then
    local path = vim.uri.to_fname(value)
    -- As for a name which open() gets.
    if not path:find('[%z\1-\31\127`]') then
      local ok, name = pcall(to_name, path)
      return ok and name or nil
    end
  end
end

local position = object({ line = uint, character = uint })
local range = object({ start = position, ['end'] = position })
local markup =
  either(text, object({ kind = text, value = text }), object({ language = text, value = text }))
local text_edit = object({ range = range, newText = text })
local insert_replace = object({ insert = range, replace = range, newText = text })

local location = either(
  object({ uri = uri, range = range }),
  object(
    { targetUri = uri, targetRange = range, targetSelectionRange = range },
    { originSelectionRange = range }
  )
)
local locations = either(location, list(location))

local item = object({ label = text }, {
  labelDetails = object({}, { detail = text, description = text }),
  kind = uint,
  tags = list(uint),
  detail = text,
  documentation = markup,
  deprecated = flag,
  preselect = flag,
  sortText = text,
  filterText = text,
  insertText = text,
  insertTextFormat = uint,
  insertTextMode = uint,
  textEdit = either(text_edit, insert_replace),
  textEditText = text,
  additionalTextEdits = list(text_edit),
  commitCharacters = list(text),
  data = text, -- Encoded by the remote, which gets it back as it is.
})

local completion = either(
  object({ items = list(item) }, {
    isIncomplete = flag,
    itemDefaults = object({}, {
      commitCharacters = list(text),
      editRange = either(range, object({ insert = range, replace = range })),
      insertTextFormat = uint,
      insertTextMode = uint,
      data = text,
    }),
  }),
  list(item)
)

local signature_help = object({
  signatures = list(object({ label = text }, {
    documentation = markup,
    activeParameter = uint,
    parameters = list(object({ label = either(text, list(uint)) }, { documentation = markup })),
  })),
}, { activeSignature = uint, activeParameter = uint })

--- All or nothing: five numbers for each token.
local function tokens(value)
  if type(value) == 'table' and #value % 5 == 0 and vim.iter(value):all(uint) then
    return value
  end
end

--- What is forwarded, with the check of the answer.
local methods = {
  ['textDocument/completion'] = completion,
  ['completionItem/resolve'] = item,
  ['textDocument/hover'] = object({ contents = either(markup, list(markup)) }, { range = range }),
  ['textDocument/signatureHelp'] = signature_help,
  ['textDocument/declaration'] = locations,
  ['textDocument/definition'] = locations,
  ['textDocument/typeDefinition'] = locations,
  ['textDocument/implementation'] = locations,
  ['textDocument/documentHighlight'] = list(object({ range = range }, { kind = uint })),
  ['textDocument/semanticTokens/full'] = object({ data = tokens }),
}

--- @param value any A provider which is a flag or options. The options are not needed here.
local function enabled(value)
  return (value == true or type(value) == 'table') or nil
end

--- The capabilities of a server which are offered here.
local offered = object({}, {
  completionProvider = object({}, {
    triggerCharacters = list(text),
    allCommitCharacters = list(text),
    resolveProvider = flag,
  }),
  signatureHelpProvider = object({}, {
    triggerCharacters = list(text),
    retriggerCharacters = list(text),
  }),
  semanticTokensProvider = object({
    legend = object({ tokenTypes = list(text), tokenModifiers = list(text) }),
  }),
  hoverProvider = enabled,
  declarationProvider = enabled,
  definitionProvider = enabled,
  typeDefinitionProvider = enabled,
  implementationProvider = enabled,
  documentHighlightProvider = enabled,
})

local server_info =
  object({ id = uint, name = text, encoding = text, home = text, capabilities = offered })

--- @class (private) nvim.remotesync.lsp.Client
--- @field cmd function Of the local client. Names it also after |:lsp| restarted it.
--- @field waiting table<integer, fun(err: any, result: any, cancelled: true?)> Replies, by request
--- id.

--- @class (private) nvim.remotesync.lsp.Session
--- @field chan integer The channel of the edits.
--- @field clients table<integer, nvim.remotesync.lsp.Client> By the id on the remote.

local sessions = {} --- @type table<integer, nvim.remotesync.lsp.Session> By buffer.

local last_request = 0

--- @param err any From the remote.
--- @return lsp.ResponseError
local function response_error(err)
  err = type(err) == 'table' and err or {}
  return {
    code = type(err.code) == 'number' and err.code --[[@as integer]] or errors.InternalError,
    message = type(err.message) == 'string' and err.message or 'error on the remote',
  }
end

--- Stands in for the server process of one local client.
---
--- @param buf integer
--- @param chan integer
--- @param server table As checked by `server_info`.
--- @param waiting table<integer, fun(err: any, result: any, cancelled: true?)>
--- @return fun(dispatchers: vim.lsp.rpc.Dispatchers): vim.lsp.rpc.Client
local function proxy(buf, chan, server, waiting)
  local remotesync = require('nvim.remotesync')
  local to_name = remotesync._namer(buf, server.home)
  local capabilities = server.capabilities
  if capabilities.semanticTokensProvider then
    capabilities.semanticTokensProvider.full = true
  end
  capabilities.positionEncoding = server.encoding
  -- Nvim asks for semantic tokens again only after it told the server about a change. That is
  -- dropped here: the remote's client tells the server itself.
  capabilities.textDocumentSync =
    { openClose = true, change = vim.lsp.protocol.TextDocumentSyncKind.Incremental }

  return function(dispatchers)
    local closing = false
    local function exit()
      if not closing then
        closing = true
        for _, reply in pairs(waiting) do
          reply(nil, nil, true)
        end
        dispatchers.on_exit(0, 0)
      end
    end

    local function request(method, params, callback, on_reply)
      last_request = last_request + 1
      local id = last_request
      local function done()
        waiting[id] = nil
        if on_reply then
          on_reply(id)
        end
      end
      if method == 'initialize' or method == 'shutdown' then
        vim.schedule(function()
          done()
          callback(nil, method == 'initialize' and { capabilities = capabilities } or nil)
        end)
        return true, id
      end
      if
        not methods[method]
        or not remotesync._notify(buf, chan, request_code, server.id, id, method, params)
      then
        return false
      end
      local timer = vim.defer_fn(function()
        if waiting[id] then
          waiting[id]({ message = 'no answer from the remote' })
        end
      end, M._timeout)
      -- Not inside the loop which reads the answers: a handler can fail, or wait for another one.
      local reply = vim.schedule_wrap(callback)
      waiting[id] = function(err, result, cancelled)
        if not timer:is_closing() then
          timer:close()
        end
        done()
        if cancelled then
          return
        elseif err == nil or err == vim.NIL then
          reply(nil, methods[method](result, to_name))
        else
          reply(response_error(err))
        end
      end
      return true, id
    end

    return {
      request = request,
      notify = function(method, params)
        if method == 'exit' then
          exit()
        elseif method == '$/cancelRequest' and waiting[params.id] then
          waiting[params.id](nil, nil, true)
        end
        return true
      end,
      is_closing = function()
        return closing
      end,
      terminate = exit,
    }
  end
end

--- @param buf integer
--- @param session nvim.remotesync.lsp.Session
--- @param server table As checked by `server_info`.
local function start_client(buf, session, server)
  if
    session.clients[server.id]
    or not vim.list_contains({ 'utf-8', 'utf-16', 'utf-32' }, server.encoding)
  then
    return
  end
  local waiting = {}
  local cmd = proxy(buf, session.chan, server, waiting)
  -- |:lsp| restart takes clients with the same name and folders for one. Each is for one buffer.
  local folder = ('%s#%d'):format(api.nvim_buf_get_name(buf), server.id)
  vim.lsp.start({
    name = 'remote:' .. server.name:gsub('[%z\1-\31\127]', ' '),
    cmd = cmd,
    workspace_folders = { { uri = folder, name = folder } },
  }, {
    bufnr = buf,
    reuse_client = function()
      return false
    end,
  })
  session.clients[server.id] = { cmd = cmd, waiting = waiting }
end

--- @param client nvim.remotesync.lsp.Client
local function stop_client(client)
  for _, lsp_client in ipairs(vim.lsp.get_clients({ _uninitialized = true })) do
    if lsp_client.config.cmd == client.cmd then
      lsp_client:stop(true)
    end
  end
end

--- Handles what the remote says about its language servers. It is not trusted.
---
--- @param buf integer
--- @param chan integer The channel of the edits.
--- @param message any[]
function M.receive(buf, chan, message)
  local session = sessions[buf] or { chan = chan, clients = {} }
  sessions[buf] = session
  local event, value, id, err, result = unpack(message, 1, 5)
  if event == 'client' then
    local server = server_info(value)
    if server then
      start_client(buf, session, server)
    end
    return
  end
  local client = session.clients[value]
  if not client then
    return
  elseif event == 'stop' then
    session.clients[value] = nil
    stop_client(client)
  elseif event == 'response' and client.waiting[id] then
    client.waiting[id](err, result)
  end
end

--- Stops the clients of a buffer which belong to a connection.
---
--- @param buf integer
--- @param chan integer The channel of the edits.
function M.detach(buf, chan)
  local session = sessions[buf]
  if session and session.chan == chan then
    sessions[buf] = nil
    for _, client in pairs(session.clients) do
      stop_client(client)
    end
  end
end

-- The remote side. Runs in the remote Nvim, called through RPC.

--- Where to send answers, by the id of the remote buffer.
local inboxes = {} --- @type table<string, integer>

--- Tells a channel about the language servers of a buffer, now and when they change.
---
--- @param id string Names the buffer, as in `_remote_edit()`.
--- @param chan integer The second connection.
function M._remote_watch(id, chan)
  local buf = require('nvim.remotesync')._remote_buf(id)
  if not buf then -- get_clients() of no buffer is all clients.
    return
  end
  inboxes[id] = chan
  local group = api.nvim_create_augroup('nvim.remotesync.lsp.' .. chan, {})

  local function send(...)
    -- Fails if the channel closed, and |ChanClose| is still to come.
    pcall(vim.rpcnotify, chan, 'remotesync_lsp', ...)
  end

  --- @param client vim.lsp.Client
  local function send_client(client)
    send('client', {
      id = client.id,
      name = client.name,
      encoding = client.offset_encoding,
      home = vim.uv.os_homedir(),
      capabilities = client.server_capabilities,
    })
  end

  nvim_on('LspAttach', group, { buf = buf }, function(ev)
    send_client(assert(vim.lsp.get_client_by_id(ev.data.client_id)))
  end)
  nvim_on('LspDetach', group, { buf = buf }, function(ev)
    send('stop', ev.data.client_id)
  end)
  nvim_on('ChanClose', group, function()
    if assert(vim.v.event.info).id == chan then
      api.nvim_del_augroup_by_id(group)
      if inboxes[id] == chan then
        inboxes[id] = nil
      end
    end
  end)
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do
    send_client(client)
  end
end

--- Encodes the "data" of completion items as JSON. It belongs to the server, and passing it through
--- the local side as a value would not keep it, e.g. an empty object.
---
--- @param result table A completion item, list or array of items.
--- @return table
local function encode_data(result)
  local function encode(value)
    if type(value) == 'table' and value.data ~= nil then
      value.data = vim.json.encode(value.data)
    end
  end

  result = vim.deepcopy(result)
  encode(result) -- A single item.
  encode(result.itemDefaults)
  for _, entry in ipairs(result.items or result) do
    encode(entry)
  end
  return result
end

--- Forwards a request to a language server, and sends its answer back.
---
--- @param id string
--- @param chan integer The channel of the edits.
--- @param client_id integer
--- @param request_id integer
--- @param method vim.lsp.protocol.Method.ClientToServer.Request
--- @param params table
function M._remote_request(id, chan, client_id, request_id, method, params)
  local function answer(err, result)
    local has_data = method == 'textDocument/completion' or method == 'completionItem/resolve'
    if has_data and type(result) == 'table' then
      result = encode_data(result)
    end
    local inbox = inboxes[id]
    pcall(vim.rpcnotify, inbox, 'remotesync_lsp', 'response', client_id, request_id, err, result)
  end

  local buf = require('nvim.remotesync')._remote_buf(id, chan)
  local client = vim.lsp.get_client_by_id(client_id)
  if not (buf and client) then
    return answer({ code = errors.ContentModified, message = 'the remote buffer has other text' })
  end
  if params.textDocument then
    params.textDocument.uri = vim.uri.from_buf(buf)
  end
  if method == 'completionItem/resolve' and params.data then
    params.data = vim.json.decode(params.data)
  end
  if not client:request(method, params, answer, buf) then
    answer({ code = errors.InternalError, message = 'the language server stopped' })
  end
end

return M
