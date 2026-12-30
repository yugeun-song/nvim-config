-- Indentation of a C-family buffer: a .clang-format found upward, else the C coding style's (styles/c_family/). A
-- project .editorconfig applies after this and wins.
local M = {}

-- What the keys read below are in LLVM, clang-format's default style, and where its other styles differ.
local LLVM = {
  IndentWidth = 2,
  TabWidth = 8,
  ContinuationIndentWidth = 4,
  AccessModifierOffset = -2,
  IndentCaseLabels = "false",
  NamespaceIndentation = "None",
}

local PREDEFINED_STYLES = {
  google = { AccessModifierOffset = -1, IndentCaseLabels = "true" },
  chromium = { AccessModifierOffset = -1, IndentCaseLabels = "true" },
  mozilla = { ContinuationIndentWidth = 2, IndentCaseLabels = "true" },
  webkit = { IndentWidth = 4, AccessModifierOffset = -4 },
  microsoft = { IndentWidth = 4, TabWidth = 4 },
}

local MAX_WIDTH = 32

-- UseTab values (false and true are old spellings): only Never indents with spaces.
local USE_TAB_EXPANDS = {
  Never = true,
  ["false"] = true,
  ForIndentation = false,
  ForContinuationAndIndentation = false,
  AlignWithSpaces = false,
  Always = false,
  ["true"] = false,
}

-- The .clang-format documents clang-format 23 uses per extension, in order; "" is a first document without
-- Language. Older releases read .c as Cpp; everything else (.cu too) is Cpp.
local LANGUAGE_ORDER = { c = { "C", "", "Cpp" }, h = { "Cpp", "", "C" } }

-- A .clang-format is read up to this size: a repository's could be huge, or a link to /proc/self/pagemap.
local MAX_BYTES = 1024 * 1024

-- The top-level keys of each YAML document, quotes stripped.
local function documents(path)
  local fd = io.open(path, "rb")

  if not fd then
    return nil
  end

  local text = fd:read(MAX_BYTES) or ""

  fd:close()

  local docs, doc, indent = {}, nil, nil

  for line in vim.gsplit(text, "\r?\n") do
    if line:find("^%-%-%-") or line:find("^%.%.%.") then
      doc = nil
    else
      local lead, key, value = line:match("^(%s*)([%w_]+)%s*:%s*([^#]*)")

      if key and (not doc or lead == indent) then
        if not doc then
          doc, indent = {}, lead
          docs[#docs + 1] = doc
        end

        value = vim.trim(value)
        doc[key] = value:match('^"(.*)"$') or value:match("^'(.*)'$") or value
      end
    end
  end

  return docs
end

local function inherits(keys)
  return (keys.BasedOnStyle or ""):lower() == "inheritparentconfig"
end

-- The keys a .clang-format sets for this extension, or nil when no document applies (clang-format looks higher).
local function style_keys(path, extension)
  local docs = documents(path)

  if not docs or #docs == 0 then
    return docs
  end

  local default = docs[1].Language == nil and docs[1] or nil

  for _, language in ipairs(LANGUAGE_ORDER[extension] or { "Cpp", "" }) do
    if language == "" then
      if default then
        return default
      end
    else
      for _, doc in ipairs(docs) do
        if doc.Language == language then
          return default and (not doc.BasedOnStyle or inherits(doc)) and vim.tbl_extend("force", default, doc) or doc
        end
      end
    end
  end
end

-- A whole number from lowest to MAX_WIDTH, or nil. -4, 0, 4.5 or 1e10 as a width in a .clang-format would make setting
-- 'shiftwidth' raise inside FileType, and the rest of the buffer's setup (no autoformat) would not happen.
local function whole_number(value, lowest)
  local n = tonumber(value)

  return n and n == math.floor(n) and n >= lowest and n <= MAX_WIDTH and n or nil
end

-- 'cinoptions' that indent a line as clang-format does with these keys.
local function cinoptions(keys, defaults, shiftwidth)
  local continuation = whole_number(keys.ContinuationIndentWidth, 0) or defaults.ContinuationIndentWidth
  local access_offset = whole_number(keys.AccessModifierOffset, -MAX_WIDTH) or defaults.AccessModifierOffset
  local access_column = math.max(0, shiftwidth + access_offset)
  local indents_case = (keys.IndentCaseLabels or defaults.IndentCaseLabels) == "true"
  local indents_namespace = (keys.NamespaceIndentation or defaults.NamespaceIndentation) == "All"

  return table.concat({
    indents_case and ":s" or ":0",
    -- The block after a case label lines up with the label.
    "l1",
    -- C++ access modifiers, and the members after them.
    ("g%d,h%d"):format(access_column, shiftwidth - access_column),
    indents_namespace and "N0" or "N-s",
    -- extern "C"
    "E-s",
    -- C++ lambdas
    "j1",
    -- Lines broken inside parentheses line up after the innermost open one.
    "(0,u0,U1",
    "+" .. continuation,
  }, ",")
end

-- The indentation that a .clang-format's keys say.
local function indentation_of(keys, based_on)
  local defaults = vim.tbl_extend("force", LLVM, PREDEFINED_STYLES[(based_on or ""):lower()] or {})
  local shiftwidth = whole_number(keys.IndentWidth, 1) or defaults.IndentWidth
  local expands = USE_TAB_EXPANDS[keys.UseTab]

  return {
    shiftwidth = shiftwidth,
    tabstop = whole_number(keys.TabWidth, 1) or defaults.TabWidth,
    expandtab = expands == nil or expands,
    cinoptions = cinoptions(keys, defaults, shiftwidth),
  }
end

-- The indentation of the C coding style.
function M.default()
  local path = require("features.lang.c.coding_style").CLANG_FORMAT_FILE
  local keys = assert(documents(path), "cannot read " .. path)[1]

  return indentation_of(keys, keys.BasedOnStyle)
end

local function project_indentation(bufname)
  if bufname == "" then
    return nil
  end

  local files = require("features.util.upward_file").all({ ".clang-format", "_clang-format" }, vim.fs.dirname(bufname))
  local extension = bufname:match("%.(%w+)$")
  local layers = {}

  for _, file in ipairs(files) do
    local keys = style_keys(file, extension)

    if keys then
      table.insert(layers, 1, keys)

      if not inherits(keys) then
        break
      end
    end
  end

  if #layers == 0 then
    return nil
  end

  local keys = {}

  for _, layer in ipairs(layers) do
    keys = vim.tbl_extend("force", keys, layer)
  end

  return indentation_of(keys, layers[1].BasedOnStyle)
end

-- Called from FileType, so the window's option belongs to that buffer.
function M.apply(buf)
  local opt = vim.bo[buf]
  local style = project_indentation(vim.api.nvim_buf_get_name(buf)) or M.default()

  opt.tabstop = style.tabstop
  opt.shiftwidth = style.shiftwidth
  opt.softtabstop = style.shiftwidth
  opt.expandtab = style.expandtab
  opt.cinoptions = style.cinoptions

  -- Not tree-sitter's: it puts "case" a step in from "switch" in every style, and loses its place while a brace is
  -- still open. Objective-C keeps its own, which calls cindent() and lines up message arguments.
  if opt.filetype ~= "objc" then
    opt.indentexpr = "cindent(v:lnum)"
    vim.b[buf].undo_indent = (vim.b[buf].undo_indent or "setlocal cindent<") .. " | setlocal indentexpr< cinoptions<"
  end

  vim.wo[0][0].list = true
  vim.b[buf].autoformat = false
end

return M
