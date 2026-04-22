local M = {}

local state = {
  tag_entries = {}, -- Map: symbol_name -> list of entries
  root_uri = nil,
  root_dir = nil,
}

-- Worker functions must not have upvalues to be safely serialized by libuv.
local scan_worker_fn = function(chunk, root_dir)
  local sbuf = require('string.buffer')
  local json_decode = vim.json.decode

  local entries = {}

  for line in string.gmatch(chunk, '[^\r\n]+') do
    local ok_json, entry = pcall(json_decode, line)
    if ok_json and entry._type ~= 'ptag' and entry.name then
      local name = entry.name
      if not entries[name] then entries[name] = {} end

      local path = entry.path
      if path:sub(1, 1) ~= '/' then
        path = root_dir .. '/' .. path
        path = string.gsub(path, '\\', '/')
      end

      local col = 0
      if entry.pattern then
        local pat = entry.pattern:match('^/(.*)/;"$') or entry.pattern:match('^%^(.*)%$;"$')
        if pat then
          if string.sub(pat, 1, 1) == '^' then pat = string.sub(pat, 2) end
          if string.sub(pat, -1) == '$' then pat = string.sub(pat, 1, -2) end
          local s = string.find(pat, name, 1, true)
          if s then col = s - 1 end
        end
      end

      entries[name][#entries[name] + 1] = {
        path = path,
        line = entry.line and (entry.line - 1) or 0,
        col = col,
      }
    end
  end

  return sbuf.encode(entries)
end

local doc_symbol_worker_fn = function(chunk, uri)
  local sbuf = require('string.buffer')
  local json_decode = vim.json.decode

  local result = {}

  for line in string.gmatch(chunk, '[^\r\n]+') do
    local ok_json, entry = pcall(json_decode, line)
    if ok_json and entry._type ~= 'ptag' and entry.name then
      local line_num = entry.line and (entry.line - 1) or 0
      local col = 0

      if entry.pattern then
        local pat = entry.pattern:match('^/(.*)/;"$') or entry.pattern:match('^%^(.*)%$;"$')
        if pat then
          if string.sub(pat, 1, 1) == '^' then pat = string.sub(pat, 2) end
          if string.sub(pat, -1) == '$' then pat = string.sub(pat, 1, -2) end
          local s = string.find(pat, entry.name, 1, true)
          if s then col = s - 1 end
        end
      end

      result[#result + 1] = {
        name = entry.name,
        kind = 1, -- SymbolKind.File (fallback)
        location = {
          uri = uri,
          range = {
            start = { line = line_num, character = col },
            ['end'] = { line = line_num, character = col + #entry.name },
          },
        },
      }
    end
  end

  return sbuf.encode(result)
end

local function scan_workspace(dispatcher)
  if not state.root_dir then return end

  local token = 'ctags-ls/scan_workspace/' .. state.root_dir

  vim.schedule(
    function()
      dispatcher.dispatchers.notification('$/progress', {
        token = token,
        value = {
          kind = 'begin',
          title = 'ctags',
          message = 'Scanning workspace',
          percentage = 0,
        },
      })
    end
  )

  local args = {
    'ctags',
    '--output-format=json',
    '--fields=*-E',
    '--extras=*-pzq',
    '-R',
    state.root_dir,
  }

  local sbuf = require('string.buffer')
  local buf = sbuf.new()

  local new_entries = {}
  local pending_workers = 0
  local process_done = false
  local total_workers = 0

  local function merge_and_finalize()
    if process_done and pending_workers == 0 then
      state.tag_entries = new_entries
      vim.schedule(
        function()
          dispatcher.dispatchers.notification('$/progress', {
            token = token,
            value = { kind = 'end' },
          })
        end
      )
    end
  end

  local scan_work = vim.uv.new_work(
    scan_worker_fn,
    vim.schedule_wrap(function(encoded_res)
      pending_workers = pending_workers - 1
      if total_workers > 0 then
        local workers_done = total_workers - pending_workers
        local percentage = 50 + math.floor((workers_done / total_workers) * 50)
        if percentage > 100 then percentage = 100 end
        vim.schedule(
          function()
            dispatcher.dispatchers.notification('$/progress', {
              token = token,
              value = {
                kind = 'report',
                message = string.format('Parsing tags (%d%%)', percentage),
                percentage = percentage,
              },
            })
          end
        )
      end

      local decoded = sbuf.decode(encoded_res)
      for name, list in pairs(decoded) do
        if not new_entries[name] then new_entries[name] = {} end
        local target = new_entries[name]
        for _, item in ipairs(list) do
          target[#target + 1] = {
            uri = vim.uri_from_fname(item.path),
            line = item.line,
            col = item.col,
          }
        end
      end
      merge_and_finalize()
    end)
  )

  local chunks_queued = 0
  local function flush_chunk(is_last)
    local len = #buf
    if len == 0 then
      if is_last and pending_workers == 0 then vim.schedule(merge_and_finalize) end
      return
    end

    if is_last then
      local chunk = buf:get()
      pending_workers = pending_workers + 1
      chunks_queued = chunks_queued + 1
      scan_work:queue(chunk, state.root_dir)
      return
    end

    -- Extract using buffer reference avoiding intermediate string copies
    local ptr = buf:ref()
    local last_nl = nil
    for i = len - 1, 0, -1 do
      if ptr[i] == 10 then -- '\n' byte
        last_nl = i
        break
      end
    end

    if last_nl then
      local chunk = buf:get(last_nl + 1)
      pending_workers = pending_workers + 1
      chunks_queued = chunks_queued + 1
      vim.schedule(
        function()
          dispatcher.dispatchers.notification('$/progress', {
            token = token,
            value = {
              kind = 'report',
              message = string.format('Scanning... (chunk %d)', chunks_queued),
            },
          })
        end
      )
      scan_work:queue(chunk, state.root_dir)
    end
  end

  vim.system(args, {
    stdout = function(err, data)
      if err or not data then return end
      buf:put(data)
      -- Flush when buffer exceeds ~1MB to utilize multi-core parsing
      if #buf > 1024 * 1024 then flush_chunk(false) end
    end,
  }, function(obj)
    if obj.code == 0 then flush_chunk(true) end
    process_done = true
    total_workers = pending_workers
    if total_workers > 0 then
      vim.schedule(
        function()
          dispatcher.dispatchers.notification('$/progress', {
            token = token,
            value = {
              kind = 'report',
              message = 'Parsing tags (50%)',
              percentage = 50,
            },
          })
        end
      )
    end
    vim.schedule(merge_and_finalize)
  end)
end

-- Get word at LSP position using vim.regex and \k (keyword characters)
-- Safe to call in fast event context (LSP handlers)
local function get_word_at_pos(uri, pos)
  local bufnr = vim.uri_to_bufnr(uri)
  if not vim.api.nvim_buf_is_loaded(bufnr) then return nil end

  local lines = vim.api.nvim_buf_get_lines(bufnr, pos.line, pos.line + 1, false)
  local line_text = lines[1]
  if not line_text then return nil end

  local char_idx = pos.character
  local regex = vim.regex([[\k\+]])

  local start_idx = 0
  while start_idx <= #line_text do
    local s, e = regex:match_str(string.sub(line_text, start_idx + 1))
    if not s then break end

    local absolute_s = start_idx + s
    local absolute_e = start_idx + e - 1

    if char_idx >= absolute_s and char_idx <= absolute_e then
      return string.sub(line_text, absolute_s + 1, absolute_e + 1)
    end

    start_idx = start_idx + e
  end

  return nil
end

---@class tags-lsp.Dispatcher: vim.lsp.Client
local Dispatcher = {}
Dispatcher.__index = Dispatcher

function Dispatcher.new(dispatchers, _config)
  local self = setmetatable({}, Dispatcher)
  self.dispatchers = dispatchers
  self.id = 0
  self.closing = false

  -- Neovim LSP calls these methods via dot notation (e.g., rpc.request(...))
  -- so we must bind them to the instance.
  return {
    request = function(method, params, callback) return self:request(method, params, callback) end,
    notify = function(method, params) return self:notify(method, params) end,
    is_closing = function() return self:is_closing() end,
    terminate = function() return self:terminate() end,
  }
end

function Dispatcher:handle_initialize(params, callback)
  state.root_uri = params.rootUri
  if state.root_uri then
    state.root_dir = vim.uri_to_fname(state.root_uri)
    scan_workspace(self)
  end

  callback(nil, {
    capabilities = {
      definitionProvider = true,
      referencesProvider = true,
      workspaceSymbolProvider = true,
      documentSymbolProvider = true,
    },
  })
end

function Dispatcher:handle_definition(params, callback)
  local word = get_word_at_pos(params.textDocument.uri, params.position)
  if not word or not state.tag_entries[word] then
    callback(nil, nil)
    return
  end

  local result = {}
  for _, entry in ipairs(state.tag_entries[word]) do
    result[#result + 1] = {
      uri = entry.uri,
      range = {
        start = { line = entry.line, character = entry.col or 0 },
        ['end'] = { line = entry.line, character = (entry.col or 0) + #word },
      },
    }
  end
  callback(nil, result)
end

function Dispatcher:handle_workspace_symbol(params, callback)
  local query = params.query or ''
  local result = {}
  for word, entries in pairs(state.tag_entries) do
    if query == '' or string.find(word, query, 1, true) then
      for _, entry in ipairs(entries) do
        result[#result + 1] = {
          name = word,
          kind = 1, -- SymbolKind.File (fallback)
          location = {
            uri = entry.uri,
            range = {
              start = { line = entry.line, character = entry.col or 0 },
              ['end'] = { line = entry.line, character = (entry.col or 0) + #word },
            },
          },
        }
      end
    end
  end
  callback(nil, result)
end

function Dispatcher:handle_document_symbol(params, callback)
  local uri = params.textDocument.uri
  local path = vim.uri_to_fname(uri)
  local args = {
    'ctags',
    '--output-format=json',
    '--fields=*-E',
    '--extras=*-pzq',
    path,
  }

  local stringbuffer = require('string.buffer')
  local buf = stringbuffer.new()

  local doc_work = vim.uv.new_work(
    doc_symbol_worker_fn,
    vim.schedule_wrap(function(encoded_res)
      local decoded = stringbuffer.decode(encoded_res)
      callback(nil, decoded)
    end)
  )

  vim.system(args, {
    stdout = function(err, data)
      if err or not data then return end
      buf:put(data)
    end,
  }, function(obj)
    if obj.code == 0 and #buf > 0 then
      doc_work:queue(buf:get(), uri)
    else
      vim.schedule(function() callback(nil, {}) end)
    end
  end)
end

Dispatcher.handlers = {
  ['initialize'] = Dispatcher.handle_initialize,
  ['textDocument/definition'] = Dispatcher.handle_definition,
  ['textDocument/references'] = Dispatcher.handle_definition,
  ['workspace/symbol'] = Dispatcher.handle_workspace_symbol,
  ['textDocument/documentSymbol'] = Dispatcher.handle_document_symbol,
  ['shutdown'] = function(_self, _params, callback) callback(nil, nil) end,
}

function Dispatcher:request(method, params, callback)
  local handler = self.handlers[method]
  if handler then handler(self, params, callback) end

  self.id = self.id + 1
  return true, self.id
end

Dispatcher.notify_handlers = {
  ['exit'] = function(self, _params) self.dispatchers.on_exit(0, 15) end,
  ['workspace/didChangeWatchedFiles'] = function(self, _params) scan_workspace(self) end,
  ['textDocument/didSave'] = function(self, _params) scan_workspace(self) end,
}

function Dispatcher:notify(method, params)
  local handler = self.notify_handlers[method]
  if handler then handler(self, params) end
  return true
end

function Dispatcher:is_closing() return self.closing end

function Dispatcher:terminate() self.closing = true end

M.cmd = Dispatcher.new

return M
