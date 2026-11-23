-- vim: set sw=2 ts=2 sts=2 foldmethod=marker:

local api = vim.api
local uv = vim.uv

-- Retrieve lsp highlight
-- XXX: Copied from semantic_tokens.lua in runtime, so it's not the most stable code
local function modifiers_from_number(x, modifiers_table)
  local modifiers = {} ---@type table<string,boolean>
  local idx = 1
  while x > 0 do
    if bit.band(x, 1) == 1 then
      modifiers[modifiers_table[idx]] = true
    end
    x = bit.rshift(x, 1)
    idx = idx + 1
  end
  return modifiers
end

local function tokens_to_ranges(data, bufnr, client)
  local legend = client.server_capabilities.semanticTokensProvider.legend
  local token_types = legend.tokenTypes
  local token_modifiers = legend.tokenModifiers
  local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local ranges = {} ---@type STTokenRange[]

  local line ---@type integer?
  local start_char = 0
  for i = 1, #data, 5 do
    local delta_line = data[i]
    line = line and line + delta_line or delta_line
    local delta_start = data[i + 1]
    start_char = delta_line == 0 and start_char + delta_start or delta_start

    -- data[i+3] +1 because Lua tables are 1-indexed
    local token_type = token_types[data[i + 3] + 1]
    local modifiers = modifiers_from_number(data[i + 4], token_modifiers)

    local function _get_byte_pos(col)
      if col > 0 then
        local buf_line = lines[line + 1] or ''
        local ok, result
        ok, result = pcall(vim.lsp.util._str_byteindex_enc, buf_line, col, client.offset_encoding)
        if ok then
          return result
        end
        return math.min(#buf_line, col)
      end
      return col
    end

    local start_col = _get_byte_pos(start_char)
    local end_col = _get_byte_pos(start_char + data[i + 2])

    if token_type then
      ranges[#ranges + 1] = {
        line = line,
        start_col = start_col,
        end_col = end_col,
        type = token_type,
        modifiers = modifiers,
        marked = false,
      }
    end
  end

  return ranges
end

local function parse_highlights(highlights, ft)
  local line_marks = {}
  local set_mark = function(token, hl_group, delta)
    local opts = {
      hl_group = hl_group,
      end_col = token.end_col,
      priority = vim.highlight.priorities.semantic_tokens + delta,
      strict = false
    }
    table.insert(line_marks, {token.line, token.start_col, opts})
  end
  for i = 1, #highlights do
    local token = highlights[i]
    if not token.marked then
      set_mark(token, string.format('@lsp.type.%s.%s', token.type, ft), 0)
      for modifier, _ in pairs(token.modifiers) do
        set_mark(token, string.format('@lsp.mod.%s.%s', modifier, ft), 1)
        set_mark(token, string.format('@lsp.typemod.%s.%s.%s', token.type, modifier, ft), 2)
      end
      token.marked = true
    end
  end
  return line_marks
end

-- Make sure there is a client
local function on_attached(bufnr, callback)
  if vim.tbl_isempty(vim.lsp.get_clients({ bufnr = bufnr })) then
    vim.api.nvim_create_autocmd("LspAttach", {
      callback = callback,
      pattern = vim.api.nvim_buf_get_name(bufnr),
      once = true
    })
  else
    callback()
  end
end

function GetSemanticTokens(bufnr, callback, args)
  on_attached(bufnr, function()
    args = args or {}
    local num_args = #args

    local params = {textDocument = vim.lsp.util.make_text_document_params(bufnr)}
    vim.lsp.buf_request(bufnr, "textDocument/semanticTokens/full", params, function(err, result, ctx, _)
      if err or not result or not result.data then
        local bufname = vim.api.nvim_buf_get_name(bufnr)
        vim.api.nvim_err_writeln("No semantic tokens for " .. bufname)
        return
      end

      local client = vim.lsp.get_client_by_id(ctx.client_id)
      local tokens = result.data
      local highlights = tokens_to_ranges(tokens, bufnr, client)
      local ft = vim.bo[bufnr].filetype
      local items = parse_highlights(highlights, ft)

      for _, item in ipairs(items) do
        for i = 1, 3 do
          args[num_args + i] = item[i]
        end
        vim.call(callback, unpack(args))
      end
    end)
  end)
end

-- Clangd extensions

vim.lsp.handlers["textDocument/clangd.fileStatus"] = function(_, res, _, _)
  local file = vim.uri_to_fname(res.uri)
  vim.fn.UpdateLspStatus(file, res.state)
end

local MakePositionParams = function()
  local client = vim.lsp.get_clients({ bufnr = 0 })[1]
  if not client then
    return
  end
  return vim.lsp.util.make_position_params(0, client.offset_encoding)
end

local RequestBaseClass = function()
  local params = MakePositionParams()
  params.resolve = 1
  params.direction = 1

  local handler = function(_, res, ctx, _)
    if not res or vim.tbl_isempty(res) then
      vim.notify('No results')
    else
      local client = vim.lsp.get_client_by_id(ctx.client_id)
      if client then
        api.nvim_call_function("TypeHierarchyHandler", {res, client.offset_encoding})
      end
    end
  end
  vim.lsp.buf_request(0, 'textDocument/typeHierarchy', params, handler)
end

local RequestDerivedClass = function()
  local params = MakePositionParams()
  params.resolve = 1
  params.direction = 0

  local handler = function(_, res, ctx, _)
    if not res or vim.tbl_isempty(res) then
      vim.notify('No results')
    else
      local client = vim.lsp.get_client_by_id(ctx.client_id)
      if client then
        api.nvim_call_function("TypeHierarchyHandler", {res, client.offset_encoding})
      end
    end
  end
  vim.lsp.buf_request(0, 'textDocument/typeHierarchy', params, handler)
end

local RequestReferenceContainer = function()
  local params = MakePositionParams()
  local handler = function(_, res, _, _)
    if not res or vim.tbl_isempty(res) then
      vim.notify('No results')
    else
      api.nvim_call_function("ReferenceContainerHandler", {res})
    end
  end
  vim.lsp.buf_request(0, 'textDocument/references', params, handler)
end

-- Auto completion

function ShowAutoCompletion(...)
  if not vim.fn.pumvisible() == 0 then
    return
  end
  local vargs = ({...})[1]
  local force_full = vargs ~= nil

  local pos = api.nvim_win_get_cursor(0)
  local cursor_pos = pos[2]
  local line = api.nvim_get_current_line()
  local prefix = vim.fn.matchstr(string.sub(line, 1, cursor_pos), '\\k*$')
  if string.len(prefix) == 0 and not force_full then
    return
  end

  local params = MakePositionParams()
  local handler = function(err, res, _)
    if err or not res or vim.tbl_isempty(res) then
      return
    end
    local complete_items = vim.lsp.completion._lsp_to_complete_items(res, prefix)
    if vim.tbl_isempty(complete_items) then
      return
    end

    local text_edit = complete_items[1].user_data.nvim.lsp.completion_item.textEdit
    local col_start = text_edit.range.start.character
    local col_end = text_edit.range['end'].character
    local new_text = text_edit.newText
    local old_text = string.sub(line, col_start + 1, col_end)
    if old_text == new_text then
      return
    end
    if force_full then
      -- Display whole completion in pop up menu
      local insert_pos = cursor_pos + 1 - string.len(prefix)
      vim.fn.complete(insert_pos, complete_items)
    else
      -- Display a single completion (what will be TAB completed) in pum
      local insert_pos = cursor_pos + 1 - string.len(prefix)
      vim.fn.complete(insert_pos, {complete_items[1]})
    end
  end

  local bufnr = api.nvim_get_current_buf()
  vim.lsp.buf_request(bufnr, 'textDocument/completion', params, handler)
end

function GetAutoCompletion()
  local ns = api.nvim_create_namespace("autocomplete")
  local extmarks = api.nvim_buf_get_extmarks(0, ns, 0, -1, {details = true})
  if not vim.tbl_isempty(extmarks) then
    local details = extmarks[1][4]
    local text = details.virt_text[1][1]
    return text
  end
  return vim.fn.nr2char(9)
end

function CheckFormat(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local clients = vim.lsp.get_clients({ bufnr = bufnr })
  local method = "textDocument/formatting"
  local opts = { timeout_ms = 1000 }
  local ns = vim.api.nvim_create_namespace("format-check")

  local fname = vim.api.nvim_buf_get_name(bufnr)
  local path = vim.fs.find(".clang-format", {
    path = fname,
    upward = true,
    stop = vim.loop.os_homedir(),
  })[1]

  if not path then
    return
  end

  for _, client in ipairs(clients) do
    if client:supports_method(method) then
      local params = vim.lsp.util.make_formatting_params({})
      local result, err = client:request_sync(method, params, opts.timeout_ms, bufnr)
      if result and result.result then
        local diags = {}
        for _, edit in ipairs(result.result) do
          table.insert(diags, {
            lnum = edit.range.start.line,
            col = edit.range.start.character,
            severity = vim.diagnostic.severity.HINT,
            source = client.name,
            message = "Reformat required",
          })
        end
        vim.diagnostic.set(ns, bufnr, diags, {})
      elseif err then
        vim.notify(string.format('[LSP][%s] %s', client.name, err), vim.log.levels.WARN)
      end
    end
  end
end

function ClearFormatDiagnostics(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local ns = vim.api.nvim_create_namespace("format-check")
  vim.diagnostic.reset(ns, bufnr)
end

function ToggleFormatCheck(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local group_name = "FormatCheckToggle" .. bufnr
  local function autocmd(event, cb) api.nvim_create_autocmd({event}, {buffer=bufnr, group=group_name, callback=cb}) end

  vim.api.nvim_create_augroup(group_name, { clear = false })
  local existing = vim.api.nvim_get_autocmds({ group = group_name })
  if #existing > 0 then
    -- Autocmd already exists. Clear it and any diagnostics.
    vim.api.nvim_clear_autocmds({ group = group_name })
    ClearFormatDiagnostics(bufnr)
  else
    -- Create autocmd and run once.
    autocmd("BufWritePost", function() CheckFormat(bufnr) end)
    CheckFormat(bufnr)
  end
end

-- Keymaps and registration

local OnClangdAttach = function(_, bufnr)
  local function buf_set_keymap(...) api.nvim_buf_set_keymap(bufnr, ...) end
  local function user_command(...) api.nvim_buf_create_user_command(bufnr, ...) end
  local function autocmd(event, cb) api.nvim_create_autocmd({event}, {buffer=bufnr, callback = cb}) end

  -- Mappings
  local opts = { noremap=true, silent=true }

  buf_set_keymap('n', 'gd', '<cmd>lua vim.lsp.buf.definition()<CR>', opts)
  buf_set_keymap('n', 'K', '<cmd>lua vim.lsp.buf.hover()<CR>', opts)
  buf_set_keymap('i', '<C-k>', '<cmd>lua vim.lsp.buf.signature_help()<CR>', opts)
  buf_set_keymap('n', '<leader>rn', '<cmd>lua vim.lsp.buf.rename()<CR>', opts)
  buf_set_keymap('n', '<leader>qf', '<cmd>lua vim.lsp.buf.code_action()<CR>', opts)

  buf_set_keymap('n', 'gs', '<cmd>lua vim.lsp.buf.document_symbol({loclist = false})<CR>', opts)
  -- gS(workspace_symbol) is implemented in init.vim
  buf_set_keymap('n', 'gr', '<cmd>lua vim.lsp.buf.references()<CR>', opts)
  buf_set_keymap('n', '[d', '<cmd>lua vim.diagnostic.jump({count = -1, severity = vim.diagnostic.severity.ERROR})<CR>', opts)
  buf_set_keymap('n', ']d', '<cmd>lua vim.diagnostic.jump({count = 1, severity = vim.diagnostic.severity.ERROR})<CR>', opts)
  -- buf_set_keymap('n', '<leader>dig', '<cmd>lua vim.diagnostic.setqflist()<CR>', opts)

  -- Commands
  opts = { nargs=0 }

  user_command("Base", RequestBaseClass, opts)
  user_command("Derived", RequestDerivedClass, opts)
  user_command("Reference", RequestReferenceContainer, opts)
  user_command("Lint", function() ToggleFormatCheck() end, opts)
  -- Run format for the first time
  ToggleFormatCheck(bufnr)

  -- Autocommands
  autocmd('CursorHold', function() vim.lsp.buf.document_highlight() end)
  autocmd('CursorHoldI', function() vim.lsp.buf.document_highlight() end)
  autocmd('CursorMoved', function() vim.lsp.buf.clear_references() end)
  autocmd('TextChangedI', function() ShowAutoCompletion() end)

  buf_set_keymap('i', '<C-space>', '<cmd>lua ShowAutoCompletion({force_pum=true})<CR>', {noremap=true})
end

-- C++ LSP Config

vim.diagnostic.config({
  virtual_text = true
})

-- :Diagnostics [show|on|off|toggle]. Without an argument it shows them in the quickfix list.
local diagnostics_actions = {
  show = function() vim.diagnostic.setqflist() end,
  on = function() vim.diagnostic.enable(true) end,
  off = function() vim.diagnostic.enable(false) end,
  toggle = function() vim.diagnostic.enable(not vim.diagnostic.is_enabled()) end,
}

vim.api.nvim_create_user_command('Diagnostics', function(opts)
  local action = diagnostics_actions[opts.args == '' and 'show' or opts.args]
  if not action then
    vim.notify('Diagnostics: unknown action ' .. opts.args, vim.log.levels.ERROR)
    return
  end
  action()
end, {
  nargs = '?',
  desc = 'Show, enable, disable or toggle LSP diagnostics',
  complete = function(arg_lead)
    return vim.tbl_filter(function(name) return vim.startswith(name, arg_lead) end,
                          vim.tbl_keys(diagnostics_actions))
  end,
})

vim.lsp.config("clangd", {
  on_attach = OnClangdAttach,
  on_init = function(client, _)
    vim.fn['init#CheckClangd'](client.root_dir)
    vim.fn['init#CheckCMakeCache'](client.root_dir)
  end,
  init_options = {
    clangdFileStatus = true
  },
  capabilities = {
    textDocument = {
      references = {
        container = true
      }
    }
  },
  filetypes = { 'c', 'cpp' },
  root_dir = function(bufnr, on_dir)
    local fname = vim.api.nvim_buf_get_name(bufnr)
     -- Reject non-existent paths
    if vim.fn.filereadable(fname) ~= 1 then
      return
    end
    local dir = vim.fs.dirname(vim.fs.find({'.clangd', '.clang-format', '.git'}, { path = fname, upward = true })[1])
    if dir then
      on_dir(dir)
    end
  end
})

vim.lsp.enable('clangd')

-- Swift LSP Config

local OnSourceKitAttach = function(_, bufnr)
  local function buf_set_keymap(...) api.nvim_buf_set_keymap(bufnr, ...) end
  local function autocmd(event, cb) api.nvim_create_autocmd({event}, {buffer=bufnr, callback = cb}) end

  local opts = { noremap=true, silent=true }

  buf_set_keymap('n', 'gd', '<cmd>lua vim.lsp.buf.definition()<CR>', opts)
  buf_set_keymap('n', 'K', '<cmd>lua vim.lsp.buf.hover()<CR>', opts)
  buf_set_keymap('i', '<C-k>', '<cmd>lua vim.lsp.buf.signature_help()<CR>', opts)
  buf_set_keymap('n', '<leader>rn', '<cmd>lua vim.lsp.buf.rename()<CR>', opts)
  buf_set_keymap('n', '<leader>qf', '<cmd>lua vim.lsp.buf.code_action()<CR>', opts)

  buf_set_keymap('n', 'gs', '<cmd>lua vim.lsp.buf.document_symbol({loclist = false})<CR>', opts)
  -- gS(workspace_symbol) is implemented in init.vim
  buf_set_keymap('n', 'gr', '<cmd>lua vim.lsp.buf.references()<CR>', opts)
  buf_set_keymap('n', '[d', '<cmd>lua vim.diagnostic.jump({count = -1, severity = vim.diagnostic.severity.ERROR})<CR>', opts)
  buf_set_keymap('n', ']d', '<cmd>lua vim.diagnostic.jump({count = 1, severity = vim.diagnostic.severity.ERROR})<CR>', opts)

  autocmd('CursorHold', function() vim.lsp.buf.document_highlight() end)
  autocmd('CursorHoldI', function() vim.lsp.buf.document_highlight() end)
  autocmd('CursorMoved', function() vim.lsp.buf.clear_references() end)
  autocmd('TextChangedI', function() ShowAutoCompletion() end)

  buf_set_keymap('i', '<C-space>', '<cmd>lua ShowAutoCompletion({force_pum=true})<CR>', {noremap=true})
end

vim.lsp.config("sourcekit", {
  on_attach = OnSourceKitAttach,
  -- nvim-lspconfig's default also covers c/cpp/objc; restrict to swift so it
  -- doesn't attach alongside clangd on C/C++ buffers.
  filetypes = { 'swift' },
})

vim.lsp.enable('sourcekit')

-- System clipboard

local function copy(lines, _)
  require('osc52').copy(table.concat(lines, '\n'))
end

local function paste()
  return {{}, ''}
end

if vim.fn.eval("$SSH_TTY") ~= "" then
  vim.g.clipboard = {
    name = 'osc52',
    copy = {['+'] = copy, ['*'] = copy},
    paste = {['+'] = paste, ['*'] = paste},
  }
end
