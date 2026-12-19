local M = { CLIENT = "clangd_asm" }

local KEPT_CAPABILITIES =
  { "positionEncoding", "textDocumentSync", "definitionProvider", "hoverProvider", "referencesProvider" }

local TAG_PATTERN_SPECIALS = [[\.*$^~[]]

local CLANGD_PATIENCE_MS = 2000

local CSCOPE_PATIENCE_MS = 2000

local GTAGS_PATIENCE_MS = 2000

local RG_PATIENCE_MS = 2000

local RG_MAX_RESULTS = 500

local RG_MAX_COLUMNS = 500

local RG_MAX_COUNT_PER_FILE = 100

local MAX_COMPILE_DB_BYTES = 64 * 1024 * 1024

local MAX_CLANGD_CONFIG_BYTES = 64 * 1024

local C_MODE_DRIVER = "clang"

local C_MODE_BASE_FLAGS = { "-x", "c", "-D__ASSEMBLER__" }

local COMPILE_DB_CANDIDATES = { "compile_commands.json", "build/compile_commands.json" }

local ROOT_MARKERS = {
  ".clangd",
  ".clang-tidy",
  ".clang-format",
  "compile_commands.json",
  "compile_flags.txt",
  "CMakeLists.txt",
  "Makefile",
  "Kbuild",
  "configure.ac",
  ".git",
}

local RG_GLOBS = { "*.S", "*.s", "*.sx", "*.asm", "*.inc", "*.h", "*.hh", "*.hpp", "*.c", "*.cc", "*.cpp" }

local RG_EXCLUDED_GLOBS = {
  ".git",
  ".bare",
  "tags",
  "TAGS",
  "cscope.out",
  "cscope.in.out",
  "cscope.po.out",
  "cscope.files",
  "GTAGS",
  "GRTAGS",
  "GPATH",
}

local C_TYPE_KINDS = { s = true, u = true, g = true, t = true }

local NAMING_DIRECTIVES = { "set", "equ", "equiv", "eqv", "macro", "comm", "lcomm" }

local ALIAS_DIRECTIVES = { "req", "qn", "dn" }

local function in_assembler(path)
  return path:find("%.[sS]x?$") ~= nil
end

local function whole_word(symbol)
  return "%f[%w_]" .. vim.pesc(symbol) .. "%f[^%w_]"
end

-- The statement around an occurrence, up to it and without its labels.
local function statement_before(before)
  local statement, labels = before:match("[^;]*$"), 1

  while labels > 0 do
    statement, labels = statement:gsub("^%s*[%w_.$]+:", "", 1)
  end

  return statement
end

-- Whether this occurrence of a word in assembler can only be a use. Anything else may define it: a
-- label, an assignment, .req, a macro parameter, or the argument of a macro that emits a label.
local function used_here(line, first, last)
  local before, after = line:sub(1, first - 1), line:sub(last + 1)

  if before:find("\\$") then
    return true
  elseif
    line:find("^%s*#")
    or after:find("^%s*:")
    or after:find("^%s*[+%-*/|&<>]*=")
    or after:find("^%s+%.%a")
    or after:find("^[.$\\]")
  then
    return false
  end

  local statement = statement_before(before)

  if statement:find("^%s*%.$") then
    return true
  elseif statement:find("^%s*$") then
    return after:find("^%s*[,;%)]") == nil and after:find("%S") ~= nil
  elseif statement:find("^%s*%.macro%f[%s]") then
    return false
  elseif before:find("[*+%-/%%$#~!&|^%[]%s*$") then
    return true
  elseif statement:find("^%s*[%w_.$]+%s*%(") then
    return false
  end

  return before:find("%(%s*$") ~= nil
    or after:find("^%s*[%)%]*+%-/%%|&^]") ~= nil
    or (after:find("^%s*%(") ~= nil and (statement:find(",") ~= nil or after:find("^%s*%(%s*%%") ~= nil))
end

local function only_used(line, word)
  local first, last = line:find(word)

  if not first then
    return false
  end

  while first do
    if not used_here(line, first, last) then
      return false
    end

    first, last = line:find(word, last + 1)
  end

  return true
end

-- Whether this occurrence spells a definition. It only adds answers, so a form it misses costs nothing.
local function spelled_here(line, first, last)
  local before, after = line:sub(1, first - 1), line:sub(last + 1)

  if line:find("^%s*#") then
    return before:find("^%s*#%s*define%s+$") ~= nil
  end

  local statement = statement_before(before)

  if statement:find("^%s*%.?$") then
    if after:find("^%s*[:=]") then
      return true
    end

    for _, alias in ipairs(ALIAS_DIRECTIVES) do
      if after:find("^%s+%." .. alias .. "%f[^%w_]") then
        return true
      end
    end

    return false
  end

  for _, directive in ipairs(NAMING_DIRECTIVES) do
    if statement:find("^%s*%." .. directive .. "%s+$") then
      return true
    end
  end

  return false
end

local function spelled(line, word)
  local first, last = line:find(word)

  while first do
    if spelled_here(line, first, last) then
      return true
    end

    first, last = line:find(word, last + 1)
  end

  return false
end

-- cscope can miss the line that defines a word (a label, .set) and mark only its uses in that file.
local function may_define(path, word)
  local stat = vim.uv.fs_stat(path)
  local file = stat and stat.type == "file" and io.open(path, "rb")

  if not file then
    return true
  end

  local text = file:read("*a")
  local continued = false

  file:close()

  for line in (text .. "\n"):gmatch("(.-)\n") do
    if line:find(word) and (continued or not only_used(line, word)) then
      return true
    end

    continued = line:find("\\%s*$") ~= nil
  end

  return false
end

local function hit_line(hit)
  return (hit.text:gsub("^<<.->>%s*", ""))
end

-- cscope lexes assembler as C, where a mnemonic or an operand can read as a definition. A hit goes
-- only when its line proves a use and its file leaves the word nowhere else to be defined.
function M.real_definitions(hits, symbol)
  local word = whole_word(symbol)
  local used, open_files, defining = {}, {}, {}

  for _, hit in ipairs(hits) do
    if in_assembler(hit.filename) and only_used(hit_line(hit), word) then
      used[hit] = true
    else
      open_files[hit.filename] = true
    end
  end

  return vim.tbl_filter(function(hit)
    if not used[hit] then
      return true
    elseif open_files[hit.filename] then
      return false
    end

    if defining[hit.filename] == nil then
      defining[hit.filename] = may_define(hit.filename, word)
    end

    return defining[hit.filename]
  end, hits)
end

-- A tag's address is a line number, a search pattern, or both; it is never run as a command.
local function tag_line(tag, path)
  local lnum = tonumber(tag.cmd:match("^%d+"))

  if lnum then
    return lnum, vim.fn.readfile(path, "", lnum)
  end

  local lines = vim.fn.readfile(path)
  local pattern = tag.cmd:match("^/(.*)/$") or tag.cmd:match("^%?(.*)%?$")
  local compiled, regex = pcall(vim.regex, "\\C\\M" .. (pattern or ""))

  if pattern and compiled then
    for i, line in ipairs(lines) do
      if regex:match_str(line) then
        return i, lines
      end
    end
  end
end

-- ctags' assembler parser also lists a .globl, a macro called at the start of a line as a label, and
-- a macro's use as a define.
local function defines(item, word)
  if item.kind == "p" or item.kind == "x" then
    return false
  elseif not in_assembler(item.filename) then
    return true
  elseif item.kind == "s" then
    return not item.text:find("^%s*%.%a")
  elseif item.kind == "d" then
    return not only_used(item.text, whole_word(word))
  elseif item.kind ~= "l" then
    return true
  end

  local name = vim.pesc(word)

  return item.text:find("^%s*%.?" .. name .. "%s*[:=]") ~= nil or item.text:find("^%s*" .. name .. "%s+%.%a") ~= nil
end

local function raw_tags(buf, word)
  local tagcase = vim.bo[buf].tagcase

  vim.bo[buf].tagcase = "match"
  local ok, tags =
    pcall(vim.fn.taglist, "^" .. vim.fn.escape(word, TAG_PATTERN_SPECIALS) .. "$", vim.api.nvim_buf_get_name(buf))

  vim.bo[buf].tagcase = tagcase

  return ok and tags or {}
end

-- One form for paths from tags, cscope and buffers: Windows writes the same file with either separator and in
-- any case.
local IS_WINDOWS = vim.fn.has("win32") == 1

local function comparable(path)
  path = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"), { expand_env = false })

  return IS_WINDOWS and path:lower() or path
end

-- Tags assembler could mean. Code cannot name a member, a C type or a C static of another file, nor
-- another C file's #define, as no assembler includes a .c. A macro local to another assembler file can
-- reach this one through an #include. A comment can name anything.
local function tag_entries(buf, word, in_comment)
  local file = comparable(vim.api.nvim_buf_get_name(buf))
  local items = {}

  for _, tag in ipairs(raw_tags(buf, word)) do
    local path = vim.fn.fnamemodify(tag.filename, ":p")
    local stat = vim.uv.fs_stat(path)

    local nameable = in_comment
      or not (tag.struct or tag.union or tag.class)
        and (in_assembler(path) or not C_TYPE_KINDS[tag.kind])
        and (tag.static == 0 or comparable(path) == file or in_assembler(path) or (tag.kind == "d" and not path:find(
          "%.c$"
        )))

    -- A tags file can name anything, and reading a device or a pipe would never end.
    if nameable and stat and stat.type == "file" then
      local readable, lnum, lines = pcall(tag_line, tag, path)

      if readable and lnum then
        items[#items + 1] = { filename = path, lnum = lnum, text = lines[lnum] or "", kind = tag.kind }
      end
    end
  end

  return items
end

-- Comments blanked column for column, so what is left is code and every column still means the same.
local function blank_comments(lines)
  local code, open_comment = {}, false

  for i, line in ipairs(lines) do
    local parts, pos = {}, 1

    while pos <= #line do
      if open_comment then
        local _, close = line:find("*/", pos, true)
        local stop = close or #line

        parts[#parts + 1] = (" "):rep(stop - pos + 1)
        pos, open_comment = stop + 1, close == nil
      else
        local start = line:find("/[*/]", pos)

        if not start then
          parts[#parts + 1] = line:sub(pos)
          break
        end

        parts[#parts + 1] = line:sub(pos, start - 1)

        if line:sub(start, start + 1) == "//" then
          parts[#parts + 1] = (" "):rep(#line - start + 1)
          break
        end

        parts[#parts + 1] = "  "
        pos, open_comment = start + 2, true
      end
    end

    code[i] = table.concat(parts)
  end

  return code
end

-- The buffer's own lines that can define the word. ctags knows no .req and no label a macro call makes
-- (SYM_FUNC_ALIAS, SYM_INNER_LABEL; its first argument). depth: how many #if or .if enclose each line.
local function own_occurrences(buf, word, code)
  local pattern = whole_word(word)
  local file = vim.api.nvim_buf_get_name(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local found = { spelled = {}, calls = {}, operands = {}, depth = {} }
  local depth = 0

  for lnum, line in ipairs(code) do
    if line:find("^%s*#%s*if") or line:find("^%s*%.if") then
      depth = depth + 1
    elseif line:find("^%s*#%s*endif") or line:find("^%s*%.endif") then
      depth = math.max(depth - 1, 0)
    end

    found.depth[lnum] = depth

    local first, last = line:find(pattern)
    local kind, operation

    while first and kind ~= found.spelled do
      local statement = statement_before(line:sub(1, first - 1))

      if spelled_here(line, first, last) then
        kind = found.spelled
      elseif not used_here(line, first, last) and not kind then
        if statement:find("^%s*[%a_][%w_$]*%(%s*%.?$") then
          kind = found.calls
        elseif statement:find("^%s*[%a_][%w_$]*%s") then
          kind, operation = found.operands, statement:match("^%s*([%a_][%w_$]*)")
        elseif statement:find("^%s*$") and line:sub(last + 1):find("^%s*[,)]") then
          kind = found.calls
        end
      end

      if statement:find("^%s*$") and kind == nil then
        found.operation = true
      end

      first, last = line:find(pattern, last + 1)
    end

    if kind then
      kind[#kind + 1] = { filename = file, lnum = lnum, text = lines[lnum], operation = operation }
    end
  end

  return found
end

local function merged(...)
  local items, seen = {}, {}

  for _, list in ipairs({ ... }) do
    for _, item in ipairs(list) do
      local place = comparable(item.filename) .. ":" .. tostring(item.lnum)

      if not seen[place] then
        seen[place] = true
        items[#items + 1] = item
      end
    end
  end

  return items
end

-- The cscope.out nearest the current buffer's file, else the working directory's: the one database cscope_maps'
-- queries (lua/plugins/lang/c.lua) and gd read, so one tree never answers for another.
function M.cscope_database()
  local file = vim.bo.buftype == "" and vim.api.nvim_buf_get_name(0) or ""
  local from = file ~= "" and vim.fs.dirname(file) or vim.fn.getcwd()
  local database = vim.fs.find("cscope.out", { upward = true, path = from, type = "file" })[1]

  return database and vim.fs.normalize(database)
end

-- cscope_maps' query on that database with a time limit, which its get_result lacks (a slow database would hold
-- the UI). definition_items filters the find g hits itself.
local function cscope_hits(find, word)
  local database = M.cscope_database()
  local ok, cscope = pcall(require, "cscope")

  if not database or not ok or word == "" or word:sub(1, 1) == "-" or vim.fn.executable("cscope") == 0 then
    return {}
  end

  local cwd, base = vim.fn.getcwd(), vim.fs.dirname(database)
  local relative = require("cscope_maps.utils").get_rel_path
  local cmd =
    { "cscope", "-dL", "-" .. cscope.op_s_n[find], word, "-f", relative(cwd, database), "-P", relative(cwd, base) }

  local ran, result = pcall(function()
    return vim.system(cmd, { text = true }):wait(CSCOPE_PATIENCE_MS)
  end)

  if not ran or result.code ~= 0 then
    return {}
  end

  return cscope.parse_output(result.stdout or "", base)
end

local function gtags_root(buf)
  if vim.fn.executable("global") == 0 then
    return nil
  end

  local file = vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) or ""
  local from = file ~= "" and vim.fs.dirname(file) or vim.fn.getcwd()
  local gtags = vim.fs.find("GTAGS", { upward = true, path = from, type = "file" })[1]

  if gtags then
    return vim.fs.dirname(gtags)
  end

  local env_root = vim.env.GTAGSROOT

  if type(env_root) == "string" and env_root ~= "" and vim.uv.fs_stat(vim.fs.joinpath(env_root, "GTAGS")) then
    return env_root
  end

  return nil
end

local function gtags_hits(flag, word, buf)
  local root = gtags_root(buf)

  if not root or word == "" or word:sub(1, 1) == "-" then
    return {}, false
  end

  local file = vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) or ""
  local cwd = file ~= "" and vim.fs.dirname(file) or root
  local cmd = { "global", "--result=grep", "-a" }

  if flag then
    cmd[#cmd + 1] = flag
  end

  vim.list_extend(cmd, { "--", word })

  local ran, result = pcall(function()
    return vim.system(cmd, { cwd = cwd, text = true }):wait(GTAGS_PATIENCE_MS)
  end)

  if not ran or result.code ~= 0 then
    return {}, true
  end

  local items = {}

  for line in vim.gsplit(result.stdout or "", "\n", { trimempty = true }) do
    local path, lnum, text = line:match("^(.-):(%d+):(.*)$")

    if path and not (IS_WINDOWS and path:match("^[/\\][/\\]")) then
      items[#items + 1] = {
        filename = vim.fs.normalize(path, { expand_env = false }),
        lnum = tonumber(lnum),
        text = vim.trim(text),
      }
    end
  end

  return items, true
end

local NOT_EXTERNAL = { static = true, typedef = true, extern = true }

local TAG_KEYWORDS = { struct = true, union = true, enum = true }

-- A find g hit in a .c file that assembler can call: a non-static function or variable defined at file scope.
local function external_c_definition(hit, word)
  local lnum = tonumber(hit.lnum)
  local stat = lnum and hit.filename:find("%.c$") and vim.uv.fs_stat(hit.filename)

  if not stat or stat.type ~= "file" then
    return false
  end

  local lines = vim.fn.readfile(hit.filename, "", lnum)
  local line = lines[lnum] or ""
  local first, last = line:find(whole_word(word))

  if not first then
    return false
  end

  local specifiers = first > 1 and line:sub(1, first - 1) or lines[lnum - 1] or ""

  if
    not specifiers:find("^[%a_][%w_%s*]*$")
    or TAG_KEYWORDS[specifiers:match("([%a_][%w_]*)[%s*]*$")]
    or (line:sub(last + 1):find("^%s*%(") and line:find("%)%s*;%s*$"))
  then
    return false
  end

  for name in specifiers:gmatch("[%a_][%w_]*") do
    if NOT_EXTERNAL[name] then
      return false
    end
  end

  return true
end

-- A word on a line whose operation is no assembler macro is an instruction's operand. Only with tags to
-- tell: a project without them leaves every operation in doubt.
local function emits_labels(buf, operation, own_macros)
  if #vim.fn.tagfiles() == 0 or own_macros[operation] then
    return true
  end

  for _, tag in ipairs(raw_tags(buf, operation)) do
    if tag.kind == "A" or (tag.kind == "m" and in_assembler(tag.filename)) then
      return true
    end
  end

  return false
end

local function included_files(code)
  local tails = {}

  for _, line in ipairs(code) do
    local name = line:find("include", 1, true)
      and (line:match('^%s*#%s*include%s*["<]([^">]+)[">]') or line:match('^%s*%.include%s+"([^"]+)"'))

    if name then
      local tail = name:gsub("\\", "/"):gsub("^[./]+", "")

      tails[#tails + 1] = IS_WINDOWS and tail:lower() or tail
    end
  end

  return tails
end

local function among_files(path, tails)
  path = comparable(path)

  for _, tail in ipairs(tails) do
    if path == tail or vim.endswith(path, "/" .. tail) then
      return true
    end
  end

  return false
end

-- What a macro call makes is in no index as a definition: SYM_INNER_LABEL(name, ...) in assembler,
-- DEFINE_PER_CPU(type, name) in C. A file whose tags define the word adds nothing but its uses.
local function macro_made(buf, word, defined_in)
  local pattern = whole_word(word)

  return vim.tbl_filter(function(ref)
    if defined_in[comparable(ref.filename)] then
      return false
    end

    local line = hit_line(ref)

    if in_assembler(ref.filename) then
      local first, last = line:find(pattern)

      if not first or used_here(line, first, last) then
        return false
      end

      return statement_before(line:sub(1, first - 1)):find("^%s*[%a_][%w_$]*%(%s*%.?$") ~= nil
    end

    if ref.filename:find("%.h$") and spelled(line, pattern) and not line:find("^[^#]*;%s*$") then
      return true
    end

    -- File scope is where cscope sees no function, or takes the last macro call for one.
    local context = ref.text:match("^<<(.-)>>") or ""

    if context ~= "global" and context:find("%l") or line:find("^%s*#") then
      return false
    end

    local macro = line:match("^%s*(_*%u[%u%d_]*)%s*%(")

    return macro ~= nil and line:find(pattern, #macro + 1) ~= nil
  end, cscope_hits("s", word))
end

-- Nothing that may be a real definition is dropped: a tier stops the search only when it cannot be
-- wrong, or when what is left is a guess.
local function definition_items(buf, word, cursor)
  local file = vim.api.nvim_buf_get_name(buf)
  local code = blank_comments(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  local in_comment = cursor ~= nil and (code[cursor[1]] or ""):sub(cursor[2] + 1, cursor[2] + 1) == " "
  local tags = tag_entries(buf, word, in_comment)
  local own = own_occurrences(buf, word, code)

  local defining = vim.tbl_filter(function(item)
    return defines(item, word)
  end, tags)

  local at_home = merged(
    vim.tbl_filter(function(item)
      return item.filename == file
    end, defining),
    own.spelled
  )

  -- A definition inside #if or .if may not be the one built.
  local certain = #at_home > 0
    and #vim.tbl_filter(function(item)
      return (own.depth[item.lnum] or 0) > 0
    end, at_home) == 0

  if certain then
    return at_home
  end

  local word_pattern = whole_word(word)
  local raw_hits = cscope_hits("g", word)

  if #raw_hits == 0 then
    raw_hits = gtags_hits(nil, word, buf)
  end

  local hits = M.real_definitions(raw_hits, word)
  local includes = included_files(code)

  -- Outside assembler, spelling proves less: .name = is a C initializer, and C assigns as assembler defines.
  local spelled_hits = vim.tbl_filter(function(hit)
    local line = hit_line(hit)

    return spelled(line, word_pattern)
      and (
        in_assembler(hit.filename)
        or (hit.filename:find("%.h$") ~= nil and not line:find("^%s*%.") and not line:find("^[^#]*;%s*$"))
      )
  end, hits)

  local c_definitions = vim.tbl_filter(function(hit)
    return external_c_definition(hit, word)
  end, hits)

  local close_by = merged(
    vim.tbl_filter(function(item)
      return among_files(item.filename, includes)
    end, defining),
    vim.tbl_filter(function(hit)
      return among_files(hit.filename, includes)
    end, spelled_hits)
  )

  local own_macros = {}

  for lnum, line in ipairs(code) do
    local name = line:find(".macro", 1, true) and line:match("^%s*%.macro%s+([%w_$.]+)")

    if name then
      own_macros[name] = lnum
    end
  end

  local function macro_argument(operation)
    return emits_labels(buf, operation, own_macros)
  end

  -- A macro of this very file taking the word is most likely what makes it.
  local own_macro_arguments = vim.tbl_filter(function(item)
    return own_macros[item.operation] ~= nil
  end, own.operands)

  local defined_in = {}

  for _, item in ipairs(defining) do
    defined_in[comparable(item.filename)] = true
  end

  -- A word that heads a statement is a mnemonic or a macro; no macro call makes it, and looking through
  -- every use of a word as common as ret costs a second. Nor does prose call for that search.
  local made = (own.operation or in_comment) and {} or macro_made(buf, word, defined_in)

  -- A macro call in a header more often declares what one in a source file defines.
  local made_in_sources = vim.tbl_filter(function(ref)
    return not ref.filename:find("%.h$")
  end, made)

  local likely = merged(
    at_home,
    close_by,
    own.calls,
    own_macro_arguments,
    defining,
    spelled_hits,
    c_definitions,
    made_in_sources,
    made
  )

  if #likely > 0 then
    return likely
  end

  local function own_operand(item)
    return macro_argument(item.operation)
  end

  local function assembler_hit(hit)
    if not in_assembler(hit.filename) then
      return false
    end

    local line = hit_line(hit)
    local operation = line:match("^%s*([%a_][%w_$]*)%s")

    if operation then
      return macro_argument(operation)
    end

    return not line:find("^%s*" .. vim.pesc(word) .. "%s*;?%s*$")
  end

  return merged(tags, vim.tbl_filter(own_operand, own.operands), vim.tbl_filter(assembler_hit, hits))
end

-- Read as C, instructions come back as declarations. Only what the preprocessor did is true:
-- the header an #include line names, or the #define of the word.
local function preprocessed_items(buf, win, word, done)
  local client = vim.lsp.get_clients({ bufnr = buf, name = M.CLIENT })[1]

  if not client then
    return done({})
  end

  local includes = vim.api.nvim_get_current_line():find("^%s*#%s*include") ~= nil
  local define = "^%s*#%s*define%s+" .. vim.pesc(word) .. "%f[^%w_]"
  local params = vim.lsp.util.make_position_params(win, client.offset_encoding)

  local finished = false
  local timer = assert(vim.uv.new_timer())

  local function finish(items)
    if not finished then
      finished = true
      if not timer:is_closing() then
        timer:stop()
        timer:close()
      end

      done(items)
    end
  end

  local sent, id = client:request("textDocument/definition", params, function(err, result)
    local items = {}

    if not err and result then
      local locations = vim.islist(result) and result or { result }

      for _, item in ipairs(vim.lsp.util.locations_to_items(locations, client.offset_encoding)) do
        if includes or (item.text or ""):find(define) then
          items[#items + 1] = item
        end
      end
    end

    finish(items)
  end, buf)

  if not sent then
    return finish({})
  end

  timer:start(
    CLANGD_PATIENCE_MS,
    0,
    vim.schedule_wrap(function()
      pcall(client.cancel_request, client, id)
      finish({})
    end)
  )
end

local function run_builtin(keys)
  local ok, err = pcall(vim.cmd.normal, { keys, bang = true })

  if not ok then
    vim.api.nvim_echo({ { tostring(err):match("E%d+:.*") or tostring(err), "ErrorMsg" } }, true, {})
  end
end

local function open(items, word, title)
  if #items > 1 then
    require("cscope").push_tagstack()
    vim.cmd("normal! m'")

    return require("cscope.pickers.telescope").run({ cscope = { parsed_output = items, prompt_title = title } })
  end

  local line = tonumber(items[1].lnum) - 1
  local at = { line = line, character = 0 }
  local uri = vim.uri_from_fname(vim.fn.fnamemodify(items[1].filename, ":p"))

  vim.lsp.util.show_document({ uri = uri, range = { start = at, ["end"] = at } }, "utf-8", { focus = true })
  vim.fn.search("\\C\\<" .. vim.fn.escape(word, TAG_PATTERN_SPECIALS) .. "\\>", "c", line + 1)
end

-- done(buf, items), unless the cursor left the word while clangd was answering.
local function at_word(word, done)
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local cursor = vim.api.nvim_win_get_cursor(win)

  preprocessed_items(buf, win, word, function(items)
    if
      vim.api.nvim_get_current_win() == win
      and vim.api.nvim_win_get_buf(win) == buf
      and vim.deep_equal(vim.api.nvim_win_get_cursor(win), cursor)
    then
      done(buf, items)
    end
  end)
end

function M.definition()
  local word = vim.fn.expand("<cword>")

  -- \name is a parameter of the enclosing .macro, which no index holds.
  if word == "" or vim.fn.expand("<cWORD>"):find("\\" .. word, 1, true) then
    return run_builtin("gd")
  end

  local cursor = vim.api.nvim_win_get_cursor(0)

  at_word(word, function(buf, items)
    local title = "clangd " .. word

    if #items == 0 then
      items, title = definition_items(buf, word, cursor), "definitions of " .. word
    end

    if #items == 0 then
      return run_builtin("gd")
    end

    open(items, word, title)
  end)
end

function M.hover()
  local word = vim.fn.expand("<cword>")

  if word == "" then
    return run_builtin("K")
  end

  at_word(word, function(_, items)
    if #items > 0 then
      vim.lsp.buf.hover()
    else
      run_builtin("K")
    end
  end)
end

-- References clangd_asm sees in the open file and its included headers, used only once preprocessed_items has
-- already proven the cursor word is a #define macro.
local function clangd_references(buf, win, done)
  local client = vim.lsp.get_clients({ bufnr = buf, name = M.CLIENT })[1]

  if not client or not client:supports_method("textDocument/references") then
    return done({})
  end

  local params = vim.lsp.util.make_position_params(win, client.offset_encoding)

  params.context = { includeDeclaration = true }

  local finished = false
  local timer = assert(vim.uv.new_timer())

  local function finish(items)
    if not finished then
      finished = true
      if not timer:is_closing() then
        timer:stop()
        timer:close()
      end

      done(items)
    end
  end

  local sent, id = client:request("textDocument/references", params, function(err, result)
    local items = {}

    if not err and type(result) == "table" then
      local locations = vim.islist(result) and result or { result }

      for _, item in ipairs(vim.lsp.util.locations_to_items(locations, client.offset_encoding)) do
        items[#items + 1] = {
          filename = item.filename,
          lnum = tonumber(item.lnum),
          col = item.col and math.max(item.col - 1, 0) or nil,
          text = vim.trim(item.text or ""),
        }
      end
    end

    finish(items)
  end, buf)

  if not sent then
    return finish({})
  end

  timer:start(
    CLANGD_PATIENCE_MS,
    0,
    vim.schedule_wrap(function()
      pcall(client.cancel_request, client, id)
      finish({})
    end)
  )
end

-- GAS ELF/COFF file-local labels (.Lfmt, .L0, ...) start with ".L" immediately before <cword>.
-- Uppercase "L" excludes lowercase GAS directives (.globl, .text) without misclassifying cross-file symbols.
local function local_label_at_cursor(line, col0, word)
  if word:sub(1, 1) ~= "L" then
    return false
  end

  local pos = col0 + 1

  while pos > 1 and line:sub(pos - 1, pos - 1):match("[%w_]") do
    pos = pos - 1
  end

  return pos > 1 and line:sub(pos - 1, pos - 1) == "."
end

local function buffer_occurrences(buf, pattern, include_comments)
  local file = vim.api.nvim_buf_get_name(buf)
  local raw = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local scanned = include_comments and raw or blank_comments(raw)
  local items = {}

  for lnum, line in ipairs(scanned) do
    local first = line:find(pattern)

    if first then
      items[#items + 1] = {
        filename = file,
        lnum = lnum,
        col = first - 1,
        text = vim.trim(raw[lnum] or ""),
      }
    end
  end

  return items
end

local function safe_project_root(buf)
  local client = vim.lsp.get_clients({ bufnr = buf, name = M.CLIENT })[1]
  local root = client and client.root_dir

  if not root or root == "" then
    local file = vim.api.nvim_buf_get_name(buf)
    local found = file ~= "" and vim.fs.root(file, ROOT_MARKERS) or nil

    root = found
  end

  if not root or root == "" then
    return nil
  end

  root = vim.fs.normalize(root, { expand_env = false })
  if IS_WINDOWS and root:match("^[/\\][/\\]") then
    return nil
  end

  local home = vim.fs.normalize(vim.uv.os_homedir() or "", { expand_env = false })
  local tmpdir = vim.fs.normalize(vim.uv.os_tmpdir() or "", { expand_env = false })

  if root == "/" or root == home or (tmpdir ~= "" and root == tmpdir) or root:match("^%a:/?$") then
    return nil
  end

  return root
end

local function rg_references_async(root, word, done)
  if not root or vim.fn.executable("rg") == 0 or word == "" then
    return done({})
  end

  local args = {
    "rg",
    "--color=never",
    "--no-heading",
    "--with-filename",
    "--line-number",
    "--column",
    "--null",
    "--fixed-strings",
    "--word-regexp",
    "--max-columns=" .. tostring(RG_MAX_COLUMNS),
    "--max-count=" .. tostring(RG_MAX_COUNT_PER_FILE),
  }

  for _, excluded in ipairs(RG_EXCLUDED_GLOBS) do
    args[#args + 1] = "--glob=!" .. excluded
  end

  for _, glob in ipairs(RG_GLOBS) do
    args[#args + 1] = "--glob=" .. glob
  end

  vim.list_extend(args, { "--", word, root })

  local lines, rest, truncated, finished = {}, "", false, false
  local proc
  local timer = assert(vim.uv.new_timer())

  local function finish()
    if finished then
      return
    end

    finished = true
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end

    local items = {}

    for _, line in ipairs(lines) do
      local path, lnum, col, text = line:match("^(.-)%z(%d+):(%d+):(.*)$")

      if path and not (IS_WINDOWS and path:match("^[/\\][/\\]")) then
        items[#items + 1] = {
          filename = vim.fs.normalize(path, { expand_env = false }),
          lnum = tonumber(lnum),
          col = tonumber(col) - 1,
          text = vim.trim(text),
        }
      end
    end

    done(items)
  end

  local ok = pcall(function()
    proc = vim.system(args, {
      cwd = root,
      text = true,
      env = { RIPGREP_CONFIG_PATH = "" },
      stdout = function(_, data)
        if not data or truncated then
          return
        end

        data = rest .. data

        local from = 1

        while true do
          local nl = data:find("\n", from, true)

          if not nl then
            break
          end

          lines[#lines + 1] = data:sub(from, nl - 1):gsub("\r$", "")
          from = nl + 1

          if #lines >= RG_MAX_RESULTS then
            truncated = true
            pcall(proc.kill, proc, "sigterm")

            break
          end
        end

        rest = truncated and "" or data:sub(from)
      end,
    }, function()
      if rest ~= "" and not truncated then
        lines[#lines + 1] = rest
      end

      vim.schedule(finish)
    end)
  end)

  if not ok then
    return finish()
  end

  timer:start(
    RG_PATIENCE_MS,
    0,
    vim.schedule_wrap(function()
      if proc then
        pcall(proc.kill, proc, "sigterm")
      end

      finish()
    end)
  )
end

local function normalize_picker_items(items)
  local out = {}

  for _, item in ipairs(items) do
    local lnum = tonumber(item.lnum)

    if type(item.filename) == "string" and item.filename ~= "" and lnum then
      local text = type(item.text) == "string" and hit_line(item) or ""

      out[#out + 1] = {
        filename = vim.fs.normalize(vim.fn.fnamemodify(item.filename, ":p"), { expand_env = false }),
        lnum = lnum,
        col = item.col,
        text = vim.trim(text),
      }
    end
  end

  return out
end

function M.references()
  local word = vim.fn.expand("<cword>")

  if word == "" then
    return
  end

  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local cursor = vim.api.nvim_win_get_cursor(win)
  local line = vim.api.nvim_get_current_line()
  local raw_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local code = blank_comments(raw_lines)
  local in_comment = (code[cursor[1]] or ""):sub(cursor[2] + 1, cursor[2] + 1) == " "
  local picker = require("features.editor.code_search.results_picker")

  if local_label_at_cursor(line, cursor[2], word) then
    local label = "." .. word
    local hits = buffer_occurrences(buf, "%." .. vim.pesc(word) .. "%f[^%w_]", in_comment)

    if #hits == 0 then
      return vim.notify(("No references found for %s"):format(label), vim.log.levels.INFO)
    end

    return picker.open("references of " .. label, hits, label)
  end

  local function show(clangd_defs, clangd_refs)
    local has_cscope = M.cscope_database() ~= nil and vim.fn.executable("cscope") == 1
    local indexed = has_cscope and cscope_hits("s", word) or {}
    local has_index = has_cscope

    if not has_cscope then
      local refs, has_gtags = gtags_hits("-r", word, buf)

      if has_gtags then
        local g_defs = gtags_hits(nil, word, buf)
        local g_syms = gtags_hits("-s", word, buf)

        has_index = true
        indexed = merged(g_defs, refs, g_syms)
      end
    end

    local tags = tag_entries(buf, word, in_comment)
    local own = buffer_occurrences(buf, whole_word(word), in_comment)
    local defs = {}

    for _, item in ipairs(clangd_defs) do
      defs[#defs + 1] = {
        filename = item.filename,
        lnum = tonumber(item.lnum),
        col = item.col and math.max(item.col - 1, 0) or nil,
        text = vim.trim(item.text or ""),
      }
    end

    local function finish(rg_hits)
      if
        vim.api.nvim_get_current_win() ~= win
        or vim.api.nvim_win_get_buf(win) ~= buf
        or not vim.deep_equal(vim.api.nvim_win_get_cursor(win), cursor)
      then
        return
      end

      local all = normalize_picker_items(merged(defs, clangd_refs, indexed, tags, rg_hits, own))

      if #all == 0 then
        return vim.notify(("No references found for %s"):format(word), vim.log.levels.INFO)
      end

      picker.open("references of " .. word, all, word)
    end

    if has_index then
      return finish({})
    end

    rg_references_async(safe_project_root(buf), word, finish)
  end

  at_word(word, function(_, defs)
    if #defs > 0 then
      clangd_references(buf, win, function(refs)
        show(defs, refs)
      end)
    else
      show({}, {})
    end
  end)
end

-- Shell-style argument split matching cuda.lua for compile_commands.json entries.
local function split_command(cmd)
  local args, cur, quote = {}, nil, nil
  local i, n = 1, #cmd

  while i <= n do
    local c = cmd:sub(i, i)

    if quote then
      if c == quote then
        quote = nil
      elseif c == "\\" and not IS_WINDOWS and quote == '"' and i < n then
        i = i + 1
        cur = cur .. cmd:sub(i, i)
      else
        cur = cur .. c
      end
    elseif c:match("%s") then
      if cur then
        args[#args + 1], cur = cur, nil
      end
    elseif c == '"' or (c == "'" and not IS_WINDOWS) then
      quote, cur = c, cur or ""
    elseif c == "\\" and not IS_WINDOWS and i < n then
      i = i + 1
      cur = (cur or "") .. cmd:sub(i, i)
    else
      cur = (cur or "") .. c
    end

    i = i + 1
  end

  if cur then
    args[#args + 1] = cur
  end

  return args
end

local PREPROCESSOR_TAKES_NEXT = {
  ["-I"] = true,
  ["-isystem"] = true,
  ["-iquote"] = true,
  ["-idirafter"] = true,
  ["-iprefix"] = true,
  ["-iwithprefix"] = true,
  ["-iwithprefixbefore"] = true,
  ["-isysroot"] = true,
  ["-F"] = true,
  ["-iframework"] = true,
  ["-D"] = true,
  ["-U"] = true,
  ["-include"] = true,
  ["-imacros"] = true,
  ["-target"] = true,
  ["-arch"] = true,
}

local PREPROCESSOR_PREFIXES = {
  "-I",
  "-D",
  "-U",
  "-isystem",
  "-iquote",
  "-idirafter",
  "-iprefix",
  "-iwithprefix",
  "-iwithprefixbefore",
  "-isysroot",
  "-F",
  "-iframework",
  "-include",
  "-imacros",
  "--target=",
  "--include-directory=",
}

local SAFE_STANDALONE_FLAGS = {
  ["-nostdinc"] = true,
  ["-undef"] = true,
  ["-m32"] = true,
  ["-m64"] = true,
  ["-mbig-endian"] = true,
  ["-mlittle-endian"] = true,
  ["-mthumb"] = true,
  ["-marm"] = true,
}

local COMPILER_WRAPPERS = {
  ccache = true,
  sccache = true,
  distcc = true,
}

local MSVC_DRIVERS = {
  cl = true,
  ["clang-cl"] = true,
}

local MSVC_FLAG_MAP = {
  { from = "/I", to = "-I" },
  { from = "/imsvc", to = "-isystem" },
  { from = "/D", to = "-D" },
  { from = "/U", to = "-U" },
  { from = "/FI", to = "-include" },
}

local function safe_flag_value(val)
  return type(val) == "string" and val ~= "" and not (IS_WINDOWS and val:match("^[/\\][/\\]"))
end

local function is_safe_prefixed_flag(arg)
  for _, prefix in ipairs(PREPROCESSOR_PREFIXES) do
    if vim.startswith(arg, prefix) and #arg > #prefix then
      return safe_flag_value(arg:sub(#prefix + 1))
    end
  end

  return false
end

local function compiler_basename(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end

  return vim.fs.basename(path:gsub("\\", "/")):lower():gsub("%.exe$", "")
end

local WP_PREFIX = "-Wp,"

local WP_FLAG_PREFIXES = { "-D", "-U", "-I" }

local COMPILER_SUFFIXES = { "-gcc", "-cc", "-g++", "-c++", "-clang++", "-clang", "-cpp", "-as" }

-- Cross-GCC names carry the target triple in argv[1] (e.g. aarch64-linux-gnu-gcc, riscv64-unknown-elf-gcc).
local function infer_target_from_compiler(name)
  local base = name:gsub("%-%d[%d%.]*$", "")

  for _, suffix in ipairs(COMPILER_SUFFIXES) do
    if vim.endswith(base, suffix) then
      local triple = base:sub(1, #base - #suffix)

      if safe_flag_value(triple) and triple:find("^[%w_]+%-[%w_%-]+$") then
        return triple
      end
    end
  end

  return nil
end

local function append_wp_flags(out, arg)
  local parts = vim.split(arg:sub(#WP_PREFIX + 1), ",", { plain = true })
  local i = 1

  while i <= #parts do
    local p = parts[i]

    if vim.list_contains(WP_FLAG_PREFIXES, p) and safe_flag_value(parts[i + 1]) then
      out[#out + 1] = p
      out[#out + 1] = parts[i + 1]
      i = i + 1
    else
      for _, prefix in ipairs(WP_FLAG_PREFIXES) do
        if vim.startswith(p, prefix) and #p > #prefix and safe_flag_value(p:sub(#prefix + 1)) then
          out[#out + 1] = p

          break
        end
      end
    end

    i = i + 1
  end
end

-- Extract only safe preprocessor and target flags from a compile_commands.json or compile_flags.txt entry
-- and force C mode for clangd_asm, preserving cross-compiler targets across platforms and architectures.
function M._c_mode_command(entry, file, root_dir)
  local out = vim.list_extend({ C_MODE_DRIVER }, C_MODE_BASE_FLAGS)

  if type(entry) == "table" then
    local argv = type(entry.arguments) == "table" and entry.arguments
      or (type(entry.command) == "string" and split_command(entry.command))
      or {}

    local start = 1

    while start <= #argv and COMPILER_WRAPPERS[compiler_basename(argv[start])] do
      start = start + 1
    end

    local driver = compiler_basename(argv[start])
    local is_msvc = MSVC_DRIVERS[driver] == true
    local has_target = false
    local i = start + 1

    while i <= #argv do
      local a = argv[i]

      if type(a) == "string" then
        if PREPROCESSOR_TAKES_NEXT[a] and safe_flag_value(argv[i + 1]) then
          if a == "-target" then
            has_target = true
          end

          out[#out + 1] = a
          out[#out + 1] = argv[i + 1]
          i = i + 1
        elseif SAFE_STANDALONE_FLAGS[a] or is_safe_prefixed_flag(a) then
          if vim.startswith(a, "--target=") then
            has_target = true
          end

          out[#out + 1] = a
        elseif vim.startswith(a, WP_PREFIX) then
          append_wp_flags(out, a)
        elseif is_msvc then
          if a == "/X" then
            out[#out + 1] = "-nostdinc"
          else
            for _, map in ipairs(MSVC_FLAG_MAP) do
              if a == map.from and safe_flag_value(argv[i + 1]) then
                out[#out + 1] = map.to
                out[#out + 1] = argv[i + 1]
                i = i + 1

                break
              elseif vim.startswith(a, map.from) and #a > #map.from and safe_flag_value(a:sub(#map.from + 1)) then
                out[#out + 1] = map.to
                out[#out + 1] = a:sub(#map.from + 1)

                break
              end
            end
          end
        end
      end

      i = i + 1
    end

    if not has_target then
      local inferred = infer_target_from_compiler(driver)

      if inferred then
        out[#out + 1] = "--target=" .. inferred
      end
    end
  elseif type(root_dir) == "string" and root_dir ~= "" and safe_flag_value(root_dir) then
    out[#out + 1] = "-I" .. root_dir
  end

  out[#out + 1] = file

  return out
end

local function compile_flags_entry(file)
  local path = vim.fs.find("compile_flags.txt", { upward = true, path = vim.fs.dirname(file), type = "file" })[1]

  if not path then
    return nil
  end

  local st = vim.uv.fs_stat(path)

  if not st or st.type ~= "file" or st.size > MAX_CLANGD_CONFIG_BYTES then
    return nil
  end

  local fd = io.open(path, "rb")

  if not fd then
    return nil
  end

  local text = fd:read("*a")

  fd:close()

  local arguments = { C_MODE_DRIVER }

  for line in vim.gsplit(text, "\r?\n") do
    local flag = vim.trim(line)

    if flag ~= "" and flag:sub(1, 1) ~= "#" then
      arguments[#arguments + 1] = flag
    end
  end

  return { directory = vim.fs.dirname(path), arguments = arguments }
end

local function clangd_configured_db(dir)
  local cfg = vim.fs.joinpath(dir, ".clangd")
  local st = vim.uv.fs_stat(cfg)

  if not st or st.type ~= "file" or st.size > MAX_CLANGD_CONFIG_BYTES then
    return nil
  end

  local fd = io.open(cfg, "rb")

  if not fd then
    return nil
  end

  local text = fd:read("*a")

  fd:close()

  local db_dir = text:match("\n%s*CompilationDatabase:%s*([^\r\n#]+)")
    or text:match("^%s*CompilationDatabase:%s*([^\r\n#]+)")

  if not db_dir then
    return nil
  end

  db_dir = vim.trim(db_dir):gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1")
  if not safe_flag_value(db_dir) then
    return nil
  end

  local resolved = vim.fn.isabsolutepath(db_dir) == 1 and db_dir or vim.fs.joinpath(dir, db_dir)

  return vim.fs.joinpath(resolved, "compile_commands.json")
end

local function compile_db_for(file)
  for dir in vim.fs.parents(file) do
    local configured = clangd_configured_db(dir)

    if configured then
      local st = vim.uv.fs_stat(configured)

      if st and st.type == "file" and st.size <= MAX_COMPILE_DB_BYTES then
        return configured
      end
    end

    for _, rel in ipairs(COMPILE_DB_CANDIDATES) do
      local path = vim.fs.joinpath(dir, rel)
      local st = vim.uv.fs_stat(path)

      if st and st.type == "file" and st.size <= MAX_COMPILE_DB_BYTES then
        return path
      end
    end
  end

  return nil
end

local function find_compile_entry_async(db, target_key, real_key, is_win, done)
  local worker = function(db_path, wanted, wanted_real, win)
    local function clean_path(raw)
      local norm = raw:gsub("\\", "/"):gsub("/+", "/")
      local prefix = norm:match("^%a:/") or (norm:sub(1, 1) == "/" and "/" or "")
      local rest = norm:sub(#prefix + 1)
      local stack = {}

      for seg in rest:gmatch("[^/]+") do
        if seg == ".." then
          if #stack > 0 then
            stack[#stack] = nil
          end
        elseif seg ~= "." then
          stack[#stack + 1] = seg
        end
      end

      local out = prefix .. table.concat(stack, "/")

      return win and out:lower() or out
    end

    local ok, encoded = pcall(function()
      local fd = io.open(db_path, "rb")

      if not fd then
        return ""
      end

      local text = fd:read("*a")

      fd:close()

      local entries = vim.json.decode(text)

      if type(entries) ~= "table" then
        return ""
      end

      for _, e in ipairs(entries) do
        if type(e) == "table" and type(e.file) == "string" then
          local path = e.file

          if not (path:match("^/") or path:match("^%a:[/\\]")) and type(e.directory) == "string" then
            path = e.directory .. "/" .. path
          end

          local cleaned = clean_path(path)

          if cleaned == wanted or (wanted_real ~= "" and cleaned == wanted_real) then
            return vim.json.encode(e)
          end
        end
      end

      return ""
    end)

    return ok and encoded or ""
  end

  local work = vim.uv.new_work(worker, function(json)
    vim.schedule(function()
      if type(json) ~= "string" or json == "" then
        return done(nil)
      end

      local ok, entry = pcall(vim.json.decode, json)

      done(ok and type(entry) == "table" and entry or nil)
    end)
  end)

  work:queue(db, target_key, real_key or "", is_win)
end

function M.server()
  local tmp = require("features.lang.c.clangd").private_tmp()

  return {
    cmd = {
      "clangd",
      "--background-index=0",
      "--clang-tidy=0",
      "--header-insertion=never",
      "--pch-storage=memory",
      "--log=error",
      "-j=" .. vim.uv.available_parallelism(),
    },
    cmd_env = { TMPDIR = tmp, TMP = tmp, TEMP = tmp },
    filetypes = { "asm" },
    root_markers = ROOT_MARKERS,
    handlers = { ["textDocument/publishDiagnostics"] = function() end },
    before_init = function(params, config)
      local given = params.initializationOptions
      local existing = type(given) == "table" and type(given.fallbackFlags) == "table" and given.fallbackFlags or {}
      local flags = vim.list_extend(vim.deepcopy(C_MODE_BASE_FLAGS), existing)

      if type(config.root_dir) == "string" and config.root_dir ~= "" and safe_flag_value(config.root_dir) then
        flags[#flags + 1] = "-I" .. config.root_dir
      end

      local options = vim.tbl_extend("force", type(given) == "table" and given or {}, {
        fallbackFlags = flags,
      })

      params.initializationOptions = options
      config.init_options = options
    end,
    on_init = function(client)
      local kept = {}

      for _, name in ipairs(KEPT_CAPABILITIES) do
        kept[name] = client.server_capabilities[name]
      end

      client.server_capabilities = kept
    end,
    -- clangd reads assembler as C through fallbackFlags above, or through the project's .clangd. When a
    -- compile_commands.json entry compiles the .S without -x c, translate its safe preprocessor flags to C mode
    -- via compilationDatabaseChanges and re-probe once; detach only if it still cannot read the buffer.
    on_attach = function(client, buf)
      local codes = vim.lsp.protocol.ErrorCodes
      local params = {
        textDocument = vim.lsp.util.make_text_document_params(buf),
        position = { line = 0, character = 0 },
      }

      local function detach_if_attached()
        if client.attached_buffers[buf] then
          vim.lsp.buf_detach_client(buf, client.id)

          if vim.tbl_isempty(client.attached_buffers) then
            client:stop()
          end
        end
      end

      local function probe(allow_retry)
        if client:is_stopped() or not client.attached_buffers[buf] then
          return
        end

        client:request("textDocument/definition", params, function(err)
          local unreadable = err and err.code ~= codes.RequestCancelled and err.code ~= codes.ContentModified

          if not unreadable then
            return
          end

          if not allow_retry then
            return detach_if_attached()
          end

          local file = vim.api.nvim_buf_get_name(buf)

          if file == "" then
            return detach_if_attached()
          end

          local function apply(entry)
            if client:is_stopped() or not client.attached_buffers[buf] then
              return
            end

            local workdir = (type(entry) == "table" and type(entry.directory) == "string" and entry.directory)
              or client.root_dir
              or vim.fs.dirname(file)

            -- clangd's OverlayCDB keys compilationDatabaseChanges by native path separators on Windows.
            local key_file = vim.uv.fs_realpath(file) or file

            if IS_WINDOWS then
              key_file = key_file:gsub("/", "\\")
              workdir = workdir:gsub("/", "\\")
            end

            local cmd = M._c_mode_command(entry, key_file, client.root_dir)

            client:notify("workspace/didChangeConfiguration", {
              settings = {
                compilationDatabaseChanges = {
                  [key_file] = { workingDirectory = workdir, compilationCommand = cmd },
                },
              },
            })

            probe(false)
          end

          local db = compile_db_for(file)

          if db then
            local real = vim.uv.fs_realpath(file)

            find_compile_entry_async(db, comparable(file), real and comparable(real) or "", IS_WINDOWS, function(entry)
              apply(entry or compile_flags_entry(file))
            end)
          else
            apply(compile_flags_entry(file))
          end
        end, buf)
      end

      probe(true)
    end,
    keys = {
      { "gd", M.definition, desc = "Goto Definition" },
      { "gr", M.references, desc = "References", nowait = true },
      { "K", M.hover, desc = "Hover" },
    },
  }
end

local function attach(buf)
  vim.keymap.set("n", "gd", M.definition, { buffer = buf, desc = "Goto Definition" })
  vim.keymap.set("n", "gr", M.references, { buffer = buf, desc = "References", nowait = true })
  vim.keymap.set("n", "K", M.hover, { buffer = buf, desc = "Hover" })
end

-- Set up by the first buffer that needs it, which is already past its FileType: that one is attached here.
function M.setup()
  vim.api.nvim_create_autocmd("FileType", {
    group = vim.api.nvim_create_augroup("assembly_definition_navigation", { clear = true }),
    pattern = "asm",
    callback = function(args)
      attach(args.buf)
    end,
    desc = "gd, gr and K in assembler through clangd_asm, tags, cscope, gtags and ripgrep",
  })

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "asm" then
      attach(buf)
    end
  end
end

return M
