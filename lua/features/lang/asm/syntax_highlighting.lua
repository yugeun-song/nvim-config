local inline_templates = require("features.lang.asm.inline_templates")
local source_text = require("features.lang.asm.source_text")
local vocabulary = require("features.lang.asm.registers_and_keywords")

local M = {}

local api, ts = vim.api, vim.treesitter
local ns = api.nvim_create_namespace("assembly_syntax_highlighting")
local START, PREFIXED, OPERANDS, STRING = 0, 1, 2, 3

-- How far outside the window an asm statement in it may start or end, and the first step below it.
local MAX_STATEMENT_LINES = 1000
local LINES_BELOW = 50

-- Over the colours macro_body_highlighting.lua gives a line that tree-sitter misread.
local TEMPLATE_PRIORITY = vim.hl.priorities.treesitter + 4
local FILE_PRIORITY = vim.hl.priorities.treesitter + 1

local classified, classified_count = {}, 0

local function classify(word)
  local group = classified[word]

  if not group then
    group = vocabulary.is_register(word) and "@variable.builtin"
      or word:find("^[A-Z][A-Z0-9_]+$") and "@constant"
      or "@variable"

    if classified_count >= 4096 then
      classified, classified_count = {}, 0
    end

    classified[word], classified_count = group, classified_count + 1
  end

  return group
end

local function at(line, pattern, i)
  local _, e = line:find(pattern, i)

  return e
end

local function number_end(line, i)
  local e = at(line, "^%d[%w_]*", i)

  return at(line, "^%.%d[%w_]*", e + 1) or e
end

local function add(out, s, e, group)
  if out then
    local n = #out

    out[n + 1], out[n + 2], out[n + 3] = s - 1, e, group
  end
end

local function percent(line, i, nasm, tmpl)
  if nasm then
    local e = at(line, "^%%[%%$]?[%w_.]+", i)

    return e or i, e and "@variable.parameter" or "@operator"
  end

  local skip = tmpl and 2 or 1
  local e = at(line, tmpl and "^%%%%[%a_][%w_]*" or "^%%[%a_][%w_]*", i)

  if e then
    local name = line:sub(i + skip, e)

    if tmpl and vocabulary.is_ptx_register(name) then
      return at(line, "^%.[xyz]%f[^%w_]", e + 1) or e, "@variable.builtin"
    end

    if vocabulary.is_att_register(name) then
      return e, "@variable.builtin"
    end

    return e, line:sub(e + 1, e + 1) == "(" and "@keyword.modifier" or "@variable"
  end

  if tmpl and line:find("^%%[{|}]", i) then
    return i + 1, "@punctuation.bracket"
  end

  e = tmpl and (at(line, "^%%%a*%[[%w_]*%]", i) or at(line, "^%%%a?%d+", i) or at(line, "^%%=", i))

  return e or i, e and "@variable.parameter" or "@operator"
end

local function operand(line, i, c, nasm, tmpl, instruction)
  if c == "," then
    return i, "@punctuation.delimiter"
  elseif c == '"' then
    local k = i + 1

    while true do
      local q = line:find('[\\"]', k)

      if not q or line:sub(q, q) == '"' then
        return q or #line, "@string"
      end

      k = q + 2
    end
  elseif c == "'" then
    local e = at(line, "^'\\?.'", i) or not nasm and at(line, "^'\\?.", i)

    if e then
      return e, "@character"
    end

    return at(line, "^'[^']*'?", i), "@string"
  elseif c == "%" then
    return percent(line, i, nasm, tmpl)
  elseif c == "$" or c == "#" then
    local d = at(line, "^.%-?%d", i)

    return d and number_end(line, d) or i, d and "@number" or "@punctuation.special"
  elseif c == "=" then
    return i, line:find("^[%w_.$]", i + 1) and "@punctuation.special" or "@operator"
  elseif c == ":" then
    local e = at(line, "^:[%a_][%w_]*:", i)

    return e or i, e and "@keyword.modifier" or "@punctuation.delimiter"
  elseif c == "@" or c == "\\" then
    local e = at(line, "^.[%a_][%w_]*", i)

    return e or i, e and (c == "@" and "@keyword.modifier" or "@variable.parameter")
  elseif c:find("%d") then
    local e = not nasm and at(line, "^%d+[bf]", i)

    if e and not line:find("^[%w_.$]", e + 1) then
      return e, "@label"
    end

    return number_end(line, i), "@number"
  elseif c:find("[%a_.]") then
    local e = at(line, "^[%a_.$][%w_.$]*", i)
    local word = line:sub(i, e)

    if tmpl and vocabulary.is_ptx_type(word) then
      return e, "@type"
    elseif vocabulary.is_operand_keyword(line, i, e, instruction) then
      return e, "@keyword"
    elseif word:find("^[pP]%d+$") and line:find("^/[zmZM]%f[^%w_]", e + 1) then
      return e + 2, "@variable.builtin"
    end

    local group = classify(word)

    if group == "@variable.builtin" and vocabulary.is_symbol_place(line, i, e, instruction) then
      group = "@variable"
    end

    return e, group
  elseif c:find("[%[%](){}]") then
    return i, "@punctuation.bracket"
  elseif c:find("[-+*/|^&~!<>]") then
    return i, "@operator"
  end

  return i, nil
end

-- Whether the word ending at E, which starts its statement, is a name being defined: name = value, name .req register.
local function is_defined_name(line, e)
  return line:find("^%s*=[^=]", e + 1) ~= nil
    or vocabulary.ALIAS_DIRECTIVES[line:match("^%s+%.(%a+)%f[^%w_]", e + 1)] ~= nil
end

local function scan(line, i, j, state, nasm, tmpl, out)
  local instruction

  while i <= j do
    local c = line:sub(i, i)
    local e, group

    if c == " " or c == "\t" then
      e = (line:find("[^ \t]", i) or j + 1) - 1
    elseif c == "/" and line:sub(i + 1, i + 1) == "/" then
      e, group = j, "@comment"
    elseif c == "/" and line:sub(i + 1, i + 1) == "*" then
      e, group = at(line, "%*/", i + 2) or j, "@comment"
    else
      if state == START then
        local l = at(line, "^[%a_.$][%w_.$]*:", i) or at(line, "^%d+:", i)

        if l and l <= j and line:sub(l + 1, l + 1) ~= ":" then
          add(out, i, l - 1, "@label")
          i, e, group = l, l, "@punctuation.delimiter"
        end
      end

      -- A PTX guard (@p, @!%p1) precedes the instruction it predicates, and a PTX { } scope holds statements:
      -- neither ends the statement's start.
      if not e and state == START and c == "@" then
        e = at(line, "^@!?%%*[%a_][%w_]*", i)
        group = e and "@keyword.conditional"
      elseif not e and state == START and (c == "{" or c == "}") then
        e, group = i, "@punctuation.bracket"
      end

      if not e and state < OPERANDS then
        e = at(line, "^%.?[%a_][%w_.]*", i) or nasm and at(line, "^%%[%a_]+", i)
        if e and state == START and is_defined_name(line, e) then
          group, state = classify(line:sub(i, e)), line:find("^%s*=", e + 1) and OPERANDS or PREFIXED
        elseif e then
          instruction = line:sub(i, e)
          -- Alone it names the register of a C variable: register long number asm("x8").
          group = e == j and vocabulary.is_register(instruction) and "@variable.builtin" or "@function.builtin"
          state = vocabulary.PREFIXES[instruction:lower()] and PREFIXED or OPERANDS
        end
      end

      if not e and c == ";" then
        e, group, state = i, "@punctuation.delimiter", START
      elseif not e then
        state = OPERANDS
        e, group = operand(line, i, c, nasm, tmpl, instruction)
      end
    end

    e = math.min(e, j)
    if group then
      add(out, i, e, group)
    end

    i = e + 1
  end

  return state
end

local queries = {}

-- Per language and query text. Asked only with that language's tree at hand, so a failure is the grammar's (a
-- node type it lacks) and is kept too.
local function query(lang, source)
  local key = lang .. "\0" .. source

  if queries[key] == nil then
    local ok, parsed = pcall(ts.query.parse, lang, source)

    queries[key] = ok and parsed
  end

  return queries[key]
end

local cur_win, cur_buf, top_row, bot_row
local asm_file, nasm, col_limit, skips, marks, lines

local function line_at(row)
  local line = lines[row]

  if not line then
    line = api.nvim_buf_get_lines(cur_buf, row, row + 1, false)[1] or ""
    lines[row] = line
  end

  return line
end

local function row_marks(row)
  local list = marks[row]

  if not list then
    list = {}
    marks[row] = list
  end

  return list
end

local function template_text(line, i, j, state, tmpl, out)
  if state == STRING then
    add(out, i, j, "@string")

    return state
  end

  return scan(line, i, j, state, false, tmpl, out)
end

local function template_escape(text, state)
  if text == '\\"' then
    return state == STRING and OPERANDS or STRING
  elseif state ~= STRING and (text == "\\n" or text == "\\r") then
    return START
  end

  return state
end

-- One string of a template, of the lines from FIRST_ROW on.
local function paint_string(inline, template, state, is_extended, first_row)
  local text, i = inline.text, template.first

  if template.after == "argument" then
    state = START
  elseif template.after == "macro" and state ~= STRING then
    -- Nothing separates what a macro makes from the string after it, so a letter there starts a new word:
    -- LOCK_PREFIX "addl %1, %0". Anything else goes on with the instruction: INSN " %1, %0".
    state = text:find("^%a", i) and START or OPERANDS
  end

  while i <= template.last do
    local stop = math.min(text:find("[\\\n]", i) or math.huge, template.last + 1)

    if stop > i then
      local row, column = inline.position(i)

      row = first_row + row - 1
      state = template_text(
        line_at(row),
        column,
        column + stop - i - 1,
        state,
        is_extended,
        row >= top_row and row <= bot_row and row_marks(row) or nil
      )
    end

    if text:sub(stop, stop) == "\n" then
      state, i = state == STRING and STRING or START, stop + 1
    else
      state, i = template_escape(text:sub(stop, stop + 1), state), stop + 2
    end
  end

  return state
end

-- The row above the window, down from FIRST, where a statement that reaches into view cannot have started yet: one that
-- ends a statement or a block, or starts with a number, or with a name, a brace or a #define in its first column.
local function row_before_statement(first)
  local row = top_row

  while row > first and top_row - row < MAX_STATEMENT_LINES do
    local line = line_at(row)
    local starts_anew = line:find("^[%a_{}]") or line:find("^#%s*define") or line:find("^%s*%d")

    if starts_anew or (row < top_row and line:find("[;{}],?%s*\\?%s*$")) then
      break
    end

    row = row - 1
  end

  return row
end

-- The templates in view between two rows. They come from the text: tree-sitter knows no asm_inline, which is a macro,
-- and no template with a macro call in it.
local function paint_templates(first, last)
  local from = math.max(first, row_before_statement(first))
  local inline
  local below, is_cut = 0, true

  -- What follows a template says how % reads in it: a statement that the window cuts off is read to its end.
  while is_cut and below <= MAX_STATEMENT_LINES do
    local stop = math.min(last, bot_row + below) + 1
    local text = api.nvim_buf_get_lines(cur_buf, from, stop, false)

    inline = inline_templates.statements(text)

    local final = inline.statements[#inline.statements]

    is_cut = final ~= nil and not final.is_closed and #text == stop - from and stop <= last
    below = math.max(below * 2, LINES_BELOW)
  end

  for _, statement in ipairs(inline.statements) do
    local state = START

    for _, template in ipairs(statement.templates) do
      state = paint_string(inline, template, state, statement.is_extended, from)
    end
  end
end

-- Assembler as it stands, outside an assembler file, between two rows in view.
local function paint_assembler(first, last)
  local lines_there = api.nvim_buf_get_lines(cur_buf, first, math.min(last, bot_row) + 1, false)

  for i, line in ipairs(source_text.without_comments(lines_there)) do
    local row = first + i - 1

    if row >= top_row and not line:find("^%s*#") then
      scan(line, 1, #line, START, false, false, row_marks(row))
    end
  end
end

local macro_blocks = {} -- [buf] = { tick, blocks }

-- The .macro blocks of a C file. Most have none: those are read once, and again when a .macro comes into view.
local function blocks_of(buf)
  local tick, known = api.nvim_buf_get_changedtick(buf), macro_blocks[buf]

  if known and known.tick ~= tick and #known.blocks == 0 then
    local in_view = table.concat(api.nvim_buf_get_lines(buf, top_row, bot_row + 1, false), "\n")

    if not in_view:find(".macro", 1, true) then
      known.tick = tick
    end
  end

  if not known or known.tick ~= tick then
    known = { tick = tick, blocks = source_text.macro_blocks(api.nvim_buf_get_lines(buf, 0, -1, false)) }
    macro_blocks[buf] = known
  end

  return known.blocks
end

-- CUDA's inline assembly is PTX in device code, the host's assembly in host code: the same scan reads both.
local C_LANGUAGES = { c = true, cpp = true, cuda = true, objc = true }

-- The assembler in view: a C file's templates and .macro blocks, and what another language holds of C and assembler,
-- as Markdown's fenced blocks.
local function collect(ltree)
  local lang = ltree:lang()

  if lang ~= "asm" and not C_LANGUAGES[lang] then
    for _, child in pairs(ltree:children()) do
      collect(child)
    end

    return
  end

  local paint = lang == "asm" and paint_assembler or paint_templates
  local regions = ltree:included_regions()

  for i in pairs(ltree:trees()) do
    local region = regions[i] or {}
    local first, last = region[1], region[#region]

    if first and #first == 6 then
      if first[1] <= bot_row and last[4] >= top_row then
        paint(first[1], last[4])
      end
    else
      paint(0, math.huge)
      for _, block in ipairs(blocks_of(cur_buf)) do
        if block[1] <= bot_row + 1 and block[2] > top_row then
          paint_assembler(block[1] - 1, block[2] - 1)
        end
      end
    end
  end
end

local opts = { ephemeral = true, strict = false }

local function on_win(_, win, buf, top, bot)
  local highlighter = ts.highlighter.active[buf]
  local parser = highlighter and highlighter.tree

  if not parser then
    return false
  end

  cur_win, cur_buf, top_row, bot_row = win, buf, top, bot
  marks, lines = {}, {}
  asm_file = parser:lang() == "asm"
  opts.priority = asm_file and FILE_PRIORITY or TEMPLATE_PRIORITY
  if not asm_file then
    collect(parser)

    return next(marks) ~= nil
  end

  local tree = parser:trees()[1]
  local q = query("asm", "[(line_comment) (block_comment)] @comment")

  if not tree or not q then
    return false
  end

  skips = {}
  for _, node in q:iter_captures(tree:root(), buf, top, bot + 1) do
    local sr, sc, er, ec = node:range()

    -- tree-sitter-asm reads the "#3" of "lsl #3" as a comment; queries/asm/highlights.scm skips the same nodes.
    if not line_at(sr):find("^#%d", sc + 1) then
      for row = math.max(sr, top), math.min(er, bot) do
        local list = skips[row] or {}

        skips[row] = list
        list[#list + 1] = row == sr and sc or 0
        list[#list + 1] = row == er and ec or math.huge
      end
    end
  end

  nasm = api.nvim_buf_get_name(buf):lower():sub(-4) == ".asm"
  local limit = api.nvim_get_option_value("synmaxcol", { buf = buf })

  col_limit = limit > 0 and limit or math.huge

  return true
end

local function on_line(_, win, buf, row)
  if win ~= cur_win or buf ~= cur_buf then
    return
  end

  local out = marks[row]

  if asm_file then
    local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
    local i, j, state, skip = 1, math.min(#line, col_limit), START, skips[row]

    out = {}
    for k = 1, skip and #skip or 0, 2 do
      state = scan(line, i, math.min(skip[k], j), state, nasm, false, out)
      i = skip[k + 1] + 1
    end

    scan(line, i, j, state, nasm, false, out)
  end

  for k = 1, out and #out or 0, 3 do
    opts.end_col, opts.hl_group = out[k + 1], out[k + 2]
    api.nvim_buf_set_extmark(buf, ns, row, out[k], opts)
  end
end

function M.setup()
  api.nvim_create_autocmd("BufWipeout", {
    group = api.nvim_create_augroup("assembly_syntax_highlighting", { clear = true }),
    callback = function(args)
      macro_blocks[args.buf] = nil
    end,
  })

  api.nvim_set_decoration_provider(ns, { on_win = on_win, on_line = on_line })
end

-- For tests: the groups one line of assembly gets, { start, end, group } each (0-based start, exclusive end).
function M._scan_line(line, inline_template)
  local out, groups = {}, {}

  scan(line, 1, #line, START, false, inline_template, out)
  for k = 1, #out, 3 do
    groups[#groups + 1] = { out[k], out[k + 1], out[k + 2] }
  end

  return groups
end

return M
