-- The words of x86, ARM, RISC-V and PTX assembly that name no symbol: registers, and operands an instruction reserves.
-- The painter colours them (syntax_highlighting.lua), and gd looks for no C definition of one
-- (definition_lookup.lua). A word that could as well be a symbol is left out, or counts for its instruction only.
local M = {}

local function set(words)
  local t = {}

  for word in words:gmatch("%S+") do
    t[word] = true
  end

  return t
end

local registers = set([[sp wsp xzr wzr lr fp pc zero ra gp tp
  nzcv daif daifset daifclr spsel currentel fpcr fpsr cpsr spsr fpscr
  fflags frm fcsr vstart vxsat vxrm vcsr vtype vlenb
  sstatus sie stvec scounteren senvcfg sscratch sepc scause stval sip satp stimecmp
  mstatus misa medeleg mideleg mie mtvec mcounteren menvcfg mscratch mepc mcause mtval mip mhartid mvendorid marchid
  mimpid hstatus hedeleg hideleg hvip hip hie hgatp vsstatus vsepc vscause vstval vsatp vstvec vsscratch vsie vsip]])

-- Registers only behind AT&T's %.
local att_registers = set("cs ds es fs gs ss st")

local x86_patterns = {
  "^[re]?[a-d]x$",
  "^[cd]r%d+$",
  "^[a-d][hl]$",
  "^[re]?[sd]i$",
  "^[re]?[sb]p$",
  "^[re]?ip$",
  "^[sd]il$",
  "^[sb]pl$",
  "^r%d+[dwb]?$",
  "^[xyz]?mm%d+$",
  "^k[0-7]$",
}

local other_patterns = {
  "^[xwvrqdshbfatz]%d+$",
  "^f[tsa]%d+$",
  "^v%d+%.%d*[bhsdqt]$",
  "^[zp]%d+%.[bhsdq]$",
  "^pmpcfg%d+$",
  "^pmpaddr%d+$",
}

local function matches(word, patterns)
  for _, pattern in ipairs(patterns) do
    if word:find(pattern) then
      return true
    end
  end

  return false
end

-- AArch64 names a system register by its exception level. mrs, msr and the macros named after them take one; anywhere
-- else such a name is a symbol's: bl init_el1.
local function is_system_register(word)
  return word:find("_el[0-3]$") ~= nil or word:find("_el12$") ~= nil
end

local TAKES_SYSTEM_REGISTER = "^m[rs][rs]"

function M.is_x86_register(word)
  return matches(word:lower(), x86_patterns)
end

function M.is_register(word)
  word = word:lower()

  return registers[word] or matches(word, x86_patterns) or matches(word, other_patterns) or is_system_register(word)
end

function M.is_att_register(word)
  return att_registers[word:lower()] or M.is_register(word)
end

-- PTX special registers, written %%name in CUDA's inline assembly; %%tid.x and the like take their .x/.y/.z too.
local ptx_registers = set([[tid ntid laneid warpid nwarpid ctaid nctaid smid nsmid gridid clock clock64 clock_hi
  globaltimer globaltimer_lo globaltimer_hi lanemask_eq lanemask_le lanemask_lt lanemask_ge lanemask_gt
  dynamic_smem_size total_smem_size aggr_smem_size clusterid nclusterid cluster_ctaid cluster_nctaid
  cluster_ctarank cluster_nctarank is_explicit_cluster current_graph_exec]])

function M.is_ptx_register(name)
  return ptx_registers[name] or name:find("^envreg%d+$") or name:find("^pm%d+$") or name:find("^pm%d+_64$")
end

-- PTX operand types (.pred .b32 .u64 .f16x2 .v4 ...): a GAS operand never starts with these.
function M.is_ptx_type(word)
  return word == ".pred" or word:find("^%.[bsuf]%d+$") or word:find("^%.[bsuf]%d+x%d$") or word:find("^%.v[248]$")
end

-- Written before an instruction, on the same statement.
M.PREFIXES = set("lock rep repe repz repne repnz data16 data32 addr16 addr32 notrack xacquire xrelease")

-- ARM's name .req register, and .qn and .dn for NEON's: they give a register a name.
M.ALIAS_DIRECTIVES = set("req qn dn")

local ARM_SHIFTS = set("lsl lsr asr ror rrx msl uxtb uxth uxtw uxtx sxtb sxth sxtw sxtx")

-- Intel's syntax writes them before an address: dword ptr [rax], byte [rel name]. Anywhere else they are names.
local INTEL_SIZES = set("byte word dword qword tword oword xmmword ymmword zmmword ptr rel")

local CONDITIONS = set("eq ne cs hs cc lo mi pl vs vc hi ls ge lt gt le al nv")
local BARRIERS = set("sy st ld ish ishst ishld osh oshst oshld nsh nshst nshld")
local VECTOR_TYPES = set("e8 e16 e32 e64 mf8 mf4 mf2 m1 m2 m4 m8 ta tu ma mu")
local FENCE_SETS = set("iorw rw r w io i o ior iow")
local PREFETCHES = set([[pldl1keep pldl1strm pldl2keep pldl2strm pldl3keep pldl3strm
  plil1keep plil1strm plil2keep plil2strm plil3keep plil3strm
  pstl1keep pstl1strm pstl2keep pstl2strm pstl3keep pstl3strm]])

-- Operands only these instructions reserve: elsewhere ld, hi or m1 may be anyone's name. true is for directives about
-- the assembler itself, which name no symbol at all: .option push, .arch_extension sve.
local reserved_by_instruction = {
  { "^f?cs[ien]", CONDITIONS },
  { "^cinc$", CONDITIONS },
  { "^cinv$", CONDITIONS },
  { "^cneg$", CONDITIONS },
  { "^f?ccm[pn]", CONDITIONS },
  { "^d[ms]b$", BARRIERS },
  { "^isb$", BARRIERS },
  { "^vseti?vli?$", VECTOR_TYPES },
  { "^fence$", FENCE_SETS },
  { "^prfu?m$", PREFETCHES },
  { "^%.option$", true },
  { "^%.arch", true },
  { "^%.cpu$", true },
}

-- Jumps and calls whose last operand is a place in the code, never a register that holds one, and the directives whose
-- operands are symbols. ARM writes most branches as b or bl and a condition, x86 as j and one.
local TAKES_SYMBOL = set([[b bl cbz cbnz tbz tbnz call calll callq callw tail
  beqz bnez blez bgez bltz bgtz bltu bgeu bgtu bleu c.j c.jal c.beqz c.bnez
  .globl .global .weak .hidden .protected .internal .local .extern .type .size .comm .lcomm
  .quad .8byte .xword .dword .long .4byte .word .int]])

local REGISTER_JUMPS = set("jr jalr")

local takes_symbol = {}

-- Whether only a symbol fits at FIRST to LAST of LINE, whatever the word looks like: call f1, cbz x0, b1, .globl s1,
-- ldr x0, =s1, :lo12:s1, and on x86 $s1 and s1(%rip). rax stays a register in Intel's call rax.
---@param line string
---@param first integer
---@param last integer
---@param instruction string?
---@return boolean
function M.is_symbol_place(line, first, last, instruction)
  local previous = line:sub(first - 1, first - 1)

  if
    previous == "$"
    or previous == ":"
    or (previous == "=" and line:find("^[%s,]", first - 2))
    or line:find("^%([%s,]*%%", last + 1)
  then
    return true
  elseif is_system_register(line:sub(first, last):lower()) then
    return (instruction or ""):lower():find(TAKES_SYSTEM_REGISTER) == nil
  elseif not instruction or M.is_x86_register(line:sub(first, last)) then
    return false
  elseif line:find("^%s*,", last + 1) and instruction:sub(1, 1) ~= "." then
    return false
  end

  local takes = takes_symbol[instruction]

  if takes == nil then
    local name = instruction:lower()

    takes = TAKES_SYMBOL[name]
      or CONDITIONS[name:match("^bl?(%l%l)$") or name:match("^bc?%.(%l%l)$")]
      or (name:find("^j%l*$") ~= nil and not REGISTER_JUMPS[name])
      or name:find("^loop%l*$") ~= nil

    takes_symbol[instruction] = takes
  end

  return takes
end

local reserved_words = {}

-- Whether the word at FIRST to LAST of LINE is a keyword as an operand of INSTRUCTION (nil when that is not known).
---@param line string
---@param first integer
---@param last integer
---@param instruction string?
function M.is_operand_keyword(line, first, last, instruction)
  local word = line:sub(first, last):lower()

  if ARM_SHIFTS[word] then
    return true
  elseif INTEL_SIZES[word] then
    return line:find("^%s*[%w_%[.]", last + 1) ~= nil and not line:sub(1, first - 1):lower():find("%f[%w]ptr%s+$")
  elseif not instruction then
    return false
  end

  local words = reserved_words[instruction]

  if words == nil then
    words = false
    for _, rule in ipairs(reserved_by_instruction) do
      if instruction:lower():find(rule[1]) then
        words = rule[2]

        break
      end
    end

    reserved_words[instruction] = words
  end

  return words == true or (words and words[word]) or false
end

return M
