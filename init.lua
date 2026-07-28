--mod-version:3
-- init.lua -- "codemap" plugin for Lite XL
--
-- Adds a scrollable/zoomable "Code Map" view that shows one card per source
-- file (name, then a bold "Variables" list, then a bold "Functions" list)
-- and draws lines between names that occur in more than one file.
--
-- REQUIRES the community `lsp` plugin (https://github.com/lite-xl/lite-xl-lsp)
-- to already be installed AND to have a language server configured/running
-- for whatever languages you want mapped (e.g. clangd for C/C++, the Lua
-- language server for Lua, jdtls for Java, pyright/pylsp for Python,
-- typescript-language-server for JS, gopls for Go). This plugin does not
-- start or install language servers itself beyond nudging the `lsp` plugin
-- to start whatever you've already configured for a given file.
--
-- IMPORTANT CAVEAT: symbols are matched across files purely BY NAME. If
-- "parse" shows up as a function in two unrelated files, a line will be
-- drawn between them even though they aren't really the same symbol. This
-- is a simplification of "real" reference resolution (which would require
-- a textDocument/references request per symbol -- prohibitively expensive
-- to do for every symbol in a whole codebase). Tune it with
-- `min_link_name_length` / `ignored_names` below.
--
-- Install: copy this folder as `codemap/` into your `plugins` directory, so
-- you end up with plugins/codemap/init.lua and plugins/codemap/codemapview.lua

local core = require "core"
local common = require "core.common"
local config = require "core.config"
local command = require "core.command"
local keymap = require "core.keymap"

local CodeMapView = require "plugins.codemap.codemapview"

-- ---------------------------------------------------------------------
-- Config
-- ---------------------------------------------------------------------

config.plugins.codemap = common.merge({
  -- which languages to include
  enabled_languages = {
    c = true, cpp = true, lua = true,
    java = true, python = true, javascript = true, go = true,
  },
  -- directory names to never descend into
  ignore_dirs = {
    "^%.git$", "^%.svn$", "^%.hg$", "^node_modules$", "^%.venv$", "^venv$",
    "^__pycache__$", "^target$", "^build$", "^dist$", "^out$", "^%.idea$",
    "^%.vscode$",
  },
  -- hard cap on number of files scanned in one go (LSP round-trips are not free)
  max_files = 400,
  -- how long (seconds) to wait for a language server to report "initialized"
  -- before giving up on a given file
  server_wait_timeout = 5,
  -- how long (seconds) to wait for a textDocument/documentSymbol reply
  request_timeout = 5,
  -- cross-file link filtering: names shorter than this are never linked
  min_link_name_length = 3,
  -- cross-file link filtering: these names are never linked even if long enough
  ignored_names = (function()
    local names = {
      "self", "this", "err", "error", "tmp", "temp", "index", "value", "data",
      "result", "item", "items", "name", "type", "list", "main", "init",
      "new", "get", "set", "update", "start", "stop", "run",
    }
    local set = {}
    for _, n in ipairs(names) do set[n] = true end
    return set
  end)(),
}, config.plugins.codemap)


local LANGUAGE_PATTERNS = {
  c          = { "%.c$", "%.h$" },
  cpp        = { "%.cpp$", "%.cc$", "%.cxx$", "%.hpp$", "%.hh$", "%.hxx$" },
  lua        = { "%.lua$" },
  java       = { "%.java$" },
  python     = { "%.py$" },
  javascript = { "%.js$", "%.jsx$", "%.mjs$", "%.ts$", "%.tsx$" },
  go         = { "%.go$" },
}

-- LSP SymbolKind numbers (see the LSP spec, #symbolKind)
local FUNCTION_KINDS = { [6] = true, [9] = true, [12] = true } -- Method, Constructor, Function
local VARIABLE_KINDS = { [7] = true, [8] = true, [13] = true, [14] = true } -- Property, Field, Variable, Constant


-- ---------------------------------------------------------------------
-- Module state
-- ---------------------------------------------------------------------

local codemap = {}
codemap.config = config.plugins.codemap
codemap.data = { files = {}, version = 0 }
codemap.scanning = false


function codemap.matches_language(filename)
  for lang, patterns in pairs(LANGUAGE_PATTERNS) do
    if codemap.config.enabled_languages[lang] then
      for _, pat in ipairs(patterns) do
        if filename:match(pat) then return true end
      end
    end
  end
  return false
end


function codemap.get_project_files()
  local files = {}
  local ignore_dirs = codemap.config.ignore_dirs

  local function is_ignored_dir(name)
    for _, pat in ipairs(ignore_dirs) do
      if name:match(pat) then return true end
    end
    return false
  end

  local function scan(dir)
    local list = system.list_dir(dir)
    if not list then return end
    for _, name in ipairs(list) do
      local path = dir .. PATHSEP .. name
      local info = system.get_file_info(path)
      if info then
        if info.type == "dir" then
          if not is_ignored_dir(name) then scan(path) end
        elseif info.type == "file" and codemap.matches_language(name) then
          table.insert(files, path)
        end
      end
    end
  end

  scan(core.project_dir)
  return files
end


function codemap.to_uri(path)
  local p = system.absolute_path(path) or path
  p = p:gsub("\\", "/")
  if not p:match("^/") then p = "/" .. p end
  return "file://" .. p
end


-- Recursively turns an LSP DocumentSymbol[] (hierarchical) or
-- SymbolInformation[] (flat, with .location instead of .range) response
-- into two flat lists classified as variables/functions.
local function flatten_symbols(list, out)
  if not list then return end
  for _, sym in ipairs(list) do
    local rng = sym.range or (sym.location and sym.location.range)
    if rng and rng.start then
      local line = rng.start.line + 1
      local col = (rng.start.character or 0) + 1
      if FUNCTION_KINDS[sym.kind] then
        table.insert(out.functions, { name = sym.name, line = line, col = col })
      elseif VARIABLE_KINDS[sym.kind] then
        table.insert(out.variables, { name = sym.name, line = line, col = col })
      end
    end
    if sym.children and #sym.children > 0 then
      flatten_symbols(sym.children, out)
    end
  end
end


-- Sends a textDocument/documentSymbol request for `doc` using whichever
-- server the `lsp` plugin currently has running for it, and calls
-- callback(result_or_nil). This talks to the lsp plugin at a fairly low
-- level (server:push_request) rather than through a high-level helper,
-- because the exact convenience-function surface of the `lsp` plugin can
-- change between versions -- if a future version of the `lsp` plugin
-- renames/removes push_request this is the one function you'd need to fix.
function codemap.request_document_symbols(doc, callback)
  local lsp = codemap.lsp
  local active = lsp.get_active_servers(doc.filename, true)
  if #active == 0 then
    callback(nil)
    return
  end
  local server = lsp.servers_running[active[1]]
  if not server or not server.push_request then
    callback(nil)
    return
  end
  local ok = pcall(function()
    server:push_request("textDocument/documentSymbol", {
      params = { textDocument = { uri = codemap.to_uri(doc.filename) } },
      callback = function(_, response)
        if response and response.result then
          local out = { variables = {}, functions = {} }
          flatten_symbols(response.result, out)
          callback(out)
        else
          callback(nil)
        end
      end,
    })
  end)
  if not ok then callback(nil) end
end


function codemap.ensure_server_started(doc)
  pcall(codemap.lsp.start_server, doc.filename, core.project_dir)
  if codemap.lsp.open_document then
    pcall(codemap.lsp.open_document, doc)
  end
end


-- Opens `path` in the editor and moves the cursor to line/col.
function codemap.open_location(path, line, col)
  local ok, doc = pcall(core.open_doc, path)
  if not ok or not doc then
    core.error("[Code Map] Could not open %s", path)
    return
  end
  local dv = core.root_view:open_doc(doc)
  doc:set_selection(line, col or 1, line, col or 1)
  if dv and dv.scroll_to_line then
    dv:scroll_to_line(line, false, true)
  end
end


-- Kicks off an asynchronous scan of the project: finds matching files, and
-- for each one asks its active LSP server for document symbols. Runs as a
-- core.add_thread coroutine so it doesn't block the editor; large projects
-- will populate the Code Map view gradually.
function codemap.scan_and_map()
  if codemap.scanning then
    core.log("[Code Map] A scan is already in progress.")
    return
  end

  local ok, lsp = pcall(require, "plugins.lsp")
  if not ok or not lsp then
    core.error("[Code Map] This plugin requires the 'lsp' plugin to be installed and enabled.")
    return
  end
  codemap.lsp = lsp

  local files = codemap.get_project_files()
  if #files == 0 then
    core.log("[Code Map] No matching source files found under the current project.")
    return
  end

  if #files > codemap.config.max_files then
    core.log(
      "[Code Map] Found %d files, limiting the scan to the first %d " ..
      "(raise config.plugins.codemap.max_files to change this).",
      #files, codemap.config.max_files
    )
    local trimmed = {}
    for i = 1, codemap.config.max_files do trimmed[i] = files[i] end
    files = trimmed
  end

  codemap.data.files = {}
  codemap.scanning = true
  core.log("[Code Map] Scanning %d files for symbols...", #files)

  core.add_thread(function()
    for _, path in ipairs(files) do
      local doc_ok, doc = pcall(core.open_doc, path)
      if doc_ok and doc then
        codemap.ensure_server_started(doc)

        local waited = 0
        while waited < codemap.config.server_wait_timeout do
          if #lsp.get_active_servers(doc.filename, true) > 0 then break end
          coroutine.yield(0.1)
          waited = waited + 0.1
        end

        local done, symbols = false, nil
        codemap.request_document_symbols(doc, function(result)
          symbols = result
          done = true
        end)

        local waited2 = 0
        while not done and waited2 < codemap.config.request_timeout do
          coroutine.yield(0.1)
          waited2 = waited2 + 0.1
        end

        if symbols and (#symbols.variables > 0 or #symbols.functions > 0) then
          table.insert(codemap.data.files, {
            filename = path,
            variables = symbols.variables,
            functions = symbols.functions,
          })
          codemap.data.version = codemap.data.version + 1
        end
      end
      coroutine.yield()
    end

    codemap.scanning = false
    codemap.data.version = codemap.data.version + 1
    core.log("[Code Map] Scan complete: %d of %d files had symbols mapped.",
      #codemap.data.files, #files)
  end)
end


-- ---------------------------------------------------------------------
-- Commands / keymap
-- ---------------------------------------------------------------------

-- Note: this always opens a fresh "Code Map" tab rather than trying to find
-- and re-focus an existing one -- Lite XL's Node API for enumerating open
-- views differs enough between versions that a "find existing view" lookup
-- is more likely to break than to help. If you open the command repeatedly
-- you'll just get more tabs; close the extras with the usual close-tab key.
local function open_view()
  local view = CodeMapView(codemap)
  core.root_view:get_active_node():add_view(view)
  return view
end


command.add(nil, {
  ["code-map:open"] = function()
    local first_run = (codemap.data.version == 0 and #codemap.data.files == 0)
    open_view()
    if first_run then codemap.scan_and_map() end
  end,

  ["code-map:scan-project"] = function()
    codemap.scan_and_map()
  end,
})

-- command.add(CodeMapView, {...}) restricts these to when a CodeMapView is
-- the active view, so it's safe to assume core.active_view is one here.
command.add(CodeMapView, {
  ["code-map:zoom-in"] = function() core.active_view:set_zoom(core.active_view.zoom * 1.2) end,
  ["code-map:zoom-out"] = function() core.active_view:set_zoom(core.active_view.zoom / 1.2) end,
  ["code-map:zoom-reset"] = function() core.active_view:set_zoom(1.0) end,
})

keymap.add {
  ["ctrl+alt+m"]       = "code-map:open",
  ["ctrl+alt+shift+m"] = "code-map:scan-project",
  ["ctrl+="]           = "code-map:zoom-in",
  ["ctrl+-"]           = "code-map:zoom-out",
  ["ctrl+0"]           = "code-map:zoom-reset",
}


return codemap
