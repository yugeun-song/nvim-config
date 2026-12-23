local panel = require("features.dap.core.panels.buffers_and_windows")
local gdbq = require("features.dap.core.sessions.gdb_query")
local ui = require("features.dap.core.panels.highlight_groups")

local M = {}

local rows = {}
local note = nil

function M.buffer()
  local buf, created = panel.buffer("mappings", "dbg-mappings")

  if created then
    vim.keymap.set("n", "r", function()
      M.probe()
    end, { buffer = buf, nowait = true, desc = "Mappings: refresh" })

    vim.keymap.set("n", "<CR>", function()
      local line = vim.api.nvim_get_current_line()
      local start = line:match("^%s*(0x%x+)")

      if start then
        require("features.dap.core.panels.memory").show_expr(start, "target")
        require("features.dap.core.panels.layout").focus("memory")
      end
    end, { buffer = buf, nowait = true, desc = "Mappings: open region in the hex view" })
  end

  return buf
end

local function classify(name, perm)
  name = name or ""
  if name:find("%[stack%]") then
    return "DbgStack"
  end

  if name:find("heap") then
    return "DbgData"
  end

  if perm and perm:find("x") then
    return "DbgCode"
  end

  if name:find("%.bss") or name:find("%.data") then
    return "DbgData"
  end

  return "DbgValue"
end

function M.render()
  local buf = M.buffer()
  local width = panel.width(buf, 100)
  local banner = ui.banner("MAPPINGS", width, ("%d regions"):format(#rows))
  local lines = { banner }
  local hls = ui.banner_hl(0, banner, "MAPPINGS")

  if note then
    lines[#lines + 1] = "  " .. note
    hls[#hls + 1] = { #lines - 1, 0, 200, "DbgMuted" }
  end

  if #rows == 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "  No mapping information. Press r to query the target."
    panel.render(buf, lines, hls)

    return
  end

  lines[#lines + 1] = ("  %-18s %-18s %-5s %-10s %s"):format("start", "end", "perm", "size", "name")
  hls[#hls + 1] = { #lines - 1, 0, 200, "DbgMuted" }
  for _, r in ipairs(rows) do
    lines[#lines + 1] = ("  %-18s %-18s %-5s %-10s %s"):format(r.start, r.stop, r.perm, r.size, r.name)
    local ln = #lines - 1

    hls[#hls + 1] = { ln, 2, 20, "DbgAddr" }
    hls[#hls + 1] = { ln, 21, 39, "DbgAddr" }
    hls[#hls + 1] = { ln, 58, 200, classify(r.name, r.perm) }
  end

  panel.render(buf, lines, hls)
end

-- QEMU lists an x86-64 guest's regions in 0.3 s. ESPFIX alone is 65536 of them, so repeated regions are folded.
local QEMU_REGIONS = "monitor info mem"
-- Fewer repeats than this stay rows of their own.
local MIN_REPEATS = 4

-- pwndbg's vmmap, except on x86-64 and arm64 kernels: there it gives no answer within 50 seconds, and gdb serves
-- nothing else meanwhile. Returns nil and the reason when no command can list the regions.
local function regions_command(session)
  if not require("features.dap.core.sessions.session_profile").is_kbuildlab(session) then
    return "vmmap"
  end

  local arch = (session.config or {}).arch

  if arch == "x86_64" then
    return QEMU_REGIONS
  end

  if arch == "aarch64" then
    return nil, "vmmap would block gdb on an arm64 kernel. mmview in the Target tab (I) shows the memory layout."
  end

  return "vmmap"
end

local function parse_vmmap(text)
  local out = {}

  for line in text:gmatch("[^\n]+") do
    local a, b, perm, size, rest = line:match("^%s*(0x%x+)%s+(0x%x+)%s+(%S+)%s+(%x+)%s*(.*)$")

    if a then
      local offset, name = rest:match("^(%x+)%s*(.*)$")

      out[#out + 1] = {
        start = a,
        stop = b,
        perm = perm,
        size = "0x" .. size,
        name = (name and name ~= "" and name) or (offset and offset ~= "" and "" or rest) or "",
      }
    end
  end

  return out
end

-- The distance between two addresses of 16 hex digits. Lua's numbers lose the low bits of a kernel address, so the
-- halves are subtracted apart.
local function distance(from, to)
  local high = tonumber(to:sub(1, 8), 16) - tonumber(from:sub(1, 8), 16)

  return high * 2 ^ 32 + tonumber(to:sub(9), 16) - tonumber(from:sub(9), 16)
end

-- How many regions from `first` on have its size and permissions and lie at one distance from each other.
local function count_repeats(regions, first)
  local region, second = regions[first], regions[first + 1]

  if not second then
    return 1
  end

  local stride = distance(region.start, second.start)
  local last = first

  while true do
    local here, following = regions[last], regions[last + 1]

    if
      not following
      or following.size ~= region.size
      or following.perm ~= region.perm
      or distance(here.start, following.start) ~= stride
    then
      return last - first + 1, stride
    end

    last = last + 1
  end
end

-- Lines of `monitor info mem` on x86: START-END SIZE PERM. Regions repeated at one distance become one row.
local function parse_qemu_regions(text)
  local regions = {}

  for line in text:gmatch("[^\n]+") do
    local start, stop, size, perm = line:match("^(%x+)%-(%x+) (%x+) (%S+)")

    if start and #start == 16 then
      regions[#regions + 1] = { start = start, stop = stop, size = size, perm = perm }
    end
  end

  local out = {}
  local i = 1

  while i <= #regions do
    local region = regions[i]
    local repeats, stride = count_repeats(regions, i)
    local name = ""

    if repeats >= MIN_REPEATS then
      name = ("repeated %d times, every 0x%x"):format(repeats, stride)
    else
      repeats = 1
    end

    out[#out + 1] = {
      start = "0x" .. region.start,
      stop = "0x" .. regions[i + repeats - 1].stop,
      perm = region.perm,
      size = "0x" .. (region.size:gsub("^0+(%x)", "%1")),
      name = name,
    }

    i = i + repeats
  end

  return out
end

function M.probe()
  local session = gdbq.session()

  if not session then
    rows, note = {}, "No debug session is running."
    M.render()

    return
  end

  local command, reason = regions_command(session)

  if not command then
    rows, note = {}, reason
    M.render()

    return
  end

  gdbq.run(command, function(text, err)
    vim.schedule(function()
      rows = {}
      if not text then
        note = command .. " is unavailable: " .. tostring(err)
        M.render()

        return
      end

      if text:find("Undefined command") then
        note = "vmmap needs pwndbg; falling back to 'info files' is not implemented."
        M.render()

        return
      end

      note = nil
      rows = command == QEMU_REGIONS and parse_qemu_regions(text) or parse_vmmap(text)
      if #rows == 0 then
        note = command .. " returned no parsable rows."
      end

      M.render()
    end)
  end, { session = session })
end

function M.open()
  if require("features.dap.core.sessions.session_profile").block_unless_gdb("The mappings view") then
    return
  end

  local buf = M.buffer()

  panel.show(buf, 14, "Mappings")
  M.probe()
end

return M
