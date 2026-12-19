# Windows Performance

Why Neovim inside a Windows terminal feels less responsive than Linux `kitty`, what this configuration already tunes, and what you can configure in Windows itself.

## Why Windows TUI lags behind Linux kitty

Four layers sit between a keypress and the screen on Windows:

1. **ConPTY serialization**: Windows Terminal talks to `nvim.exe` through `OpenConsole.exe` (ConPTY), which parses Neovim's VT output into an internal screen buffer and re-emits VT frames to Windows Terminal. Multi-frame animations amplify that work.
2. **System timer resolution**: Windows defaults to a 15.625 ms (64 Hz) timer tick. High-frequency UI timers (such as Snacks' 120 fps scroll and indent animations) quantize into uneven bursts, and Neovim's default 50 ms `ttimeoutlen` rounds up to four ticks when `<Esc>` arrives as a raw `0x1b` byte.
3. **Process creation and antivirus scanning**: Starting processes on Windows is heavier than Linux `fork`/`exec`, and Windows Defender Real-Time Protection scans every spawned tool (`nvim.exe`, `git.exe`, `rg.exe`, `fd.exe`, `clangd.exe`) and the hundreds of Lua files read at startup.
4. **Keyboard repeat defaults**: Windows defaults to `KeyboardDelay = 1` (~500 ms initial delay) and caps standard repeat at ~30 Hz, which makes held `j`/`k` feel slower than Linux desktop defaults (e.g. 200-250 ms delay, 40-50 Hz).

## Built-in optimizations

### Everywhere (Linux, macOS and Windows)

These changes improve startup and responsiveness without changing animations or UI behavior:

- **Early bytecode cache** (`init.lua`): `vim.loader.enable()` runs at the top of `init.lua` before startup modules load.
- **File manager probe cache** (`lua/features/editor/file_managers.lua`): passing `spf`/`yazi` probes stay in `stdpath("cache")/nvim-config/file_manager_probe_cache.json`, keyed by the binary's path, size and mtime (plus `.shim` target stat on Windows).
- **Empty dashboard deferral** (`lua/plugins/util/after_first_screen.lua`): starting `nvim` with no file argument keeps LazyVim's file triggers for `nvim-lspconfig` (with Mason) and `gitsigns.nvim` instead of loading them on `VeryLazy`. Opening a file or restoring a session loads them normally.
- **Scoped tag auto-closing** (`lua/plugins/treesitter.lua`): `windwp/nvim-ts-autotag` loads only on tag-bearing filetypes (HTML, JSX/TSX, XML, Vue, Svelte, Markdown, etc.) instead of every `LazyFile`.
- **Unused built-in plugins disabled** (`lua/config/lazy.lua`): `netrwPlugin` is disabled alongside `gzip`, `tarPlugin`, `tohtml`, `tutor` and `zipPlugin`.
- **Fast `gtags` root detection** (`lua/features/editor/code_search/backends/gtags.lua`): checks for `GTAGS` upward in Lua instead of spawning `global -p` synchronously.

### Windows only

These sit behind `has("win32") == 1` and cost Linux and macOS nothing:

- **Program lookup cache and direct execution** (`lua/features/util/windows/executable_lookup_cache.lua`, `lua/plugins/lsp/fixed_commands.lua`): caches `exepath()`/`executable()` per `PATH` and `PATHEXT`, resolves Mason `.cmd` shims to their native `.exe`/`.com`, and starts npm-based language servers and formatters through `node.exe` directly instead of `cmd.exe`.
- **Early `matchit` load** (`lua/features/util/windows/lazy_nvim.lua`): runs `packadd matchit` before `lazy.nvim` expands `runtimepath`.
- **Idle-deferred plugin update checks** (`lua/features/util/windows/lazy_nvim.lua`): waits until 5 s of keyboard idle outside terminal mode (or 1 s unfocused) before `lazy.nvim` spawns `git` across plugins.

### Windows TUI only (not Neovide, not Linux or macOS)

Outside Neovide (`has("win32") == 1 and not vim.g.neovide`), `lua/config/options.lua` sets:

- `vim.g.snacks_animate = false`: turns off Snacks' multi-frame scroll and indent animations over ConPTY (`<leader>ua` still toggles them). Neovide, Linux and macOS keep animations on.
- `vim.o.ttimeoutlen = 10`: reduces raw `<Esc>` latency (skipped when `SSH_CONNECTION` or `SSH_TTY` is set).

`cursorline` stays on by default: setting `cursorlineopt = "number"` was measured as worse over ConPTY because LazyVim's statuscolumn redraws more bytes on vertical motion.

## OS and terminal tuning

### Windows Defender exclusions

Excluding Neovim's own directories and binaries from Real-Time Protection removes most startup and search overhead.

> **Security trade-off**: Real-Time Protection stops scanning excluded folders and processes. Never open untrusted repositories inside an excluded folder, and read the [security caveats](troubleshooting.md#caveats) first.

Pin **full canonical executable paths** for process exclusions. Avoid bare filenames such as `nvim.exe` or `rg.exe`: a bare name matches any binary of that name anywhere on disk (including a downloaded file in `Downloads` or `%TEMP%`).

Run in an elevated PowerShell window:

```powershell
# Folder exclusions: Neovim config and data directories only.
Add-MpPreference -ExclusionPath "$env:LOCALAPPDATA\nvim"
Add-MpPreference -ExclusionPath "$env:LOCALAPPDATA\nvim-data"

# Process exclusions: resolve full canonical paths, never bare names.
foreach ($tool in @("nvim.exe", "rg.exe", "fd.exe", "clangd.exe", "git.exe")) {
  $cmd = Get-Command $tool -ErrorAction SilentlyContinue
  if ($cmd -and $cmd.Source) {
    Add-MpPreference -ExclusionProcess $cmd.Source
  }
}
```

After adding exclusions, run `:checkhealth features.util` inside Neovim. Its Windows ACL check verifies that `%LOCALAPPDATA%\nvim`, `%LOCALAPPDATA%\nvim-data`, `%TEMP%\nvim`, and every folder on `PATH` cannot be modified by other local accounts (`Users`, `Authenticated Users`, `Everyone`, `INTERACTIVE`).

### Keyboard repeat

Lowering the initial repeat delay makes held navigation keys (`j`/`k`/`h`/`l`) respond like Linux:

```powershell
# Registry: 0 = shortest initial delay (~250 ms), 31 = fastest standard rate (~30 Hz).
# Sign out and back in for the change to take effect.
Set-ItemProperty -Path "HKCU:\Control Panel\Keyboard" -Name KeyboardDelay -Value "0"
Set-ItemProperty -Path "HKCU:\Control Panel\Keyboard" -Name KeyboardSpeed -Value "31"
```

For faster than 30 Hz repeat (matching Hyprland or kitty at 40-50 Hz), Windows FilterKeys (`HKCU:\Control Panel\Accessibility\Keyboard Response`) supports millisecond-level `AutoRepeatDelay` and `AutoRepeatRate`.

### Windows Terminal and PowerShell

- Use **Windows Terminal 1.25 or later** with its Atlas GPU text renderer enabled (default).
- Use **PowerShell 7 (`pwsh`)** rather than Windows PowerShell 5.1 as the default profile for faster shell startup and full ANSI/UTF-8 support.
- On hybrid-GPU laptops (iGPU + discrete GPU), keep Windows Terminal on one GPU in **Settings > System > Display > Graphics** (typically the integrated GPU for battery and consistent frame pacing, or the discrete GPU if connected to an external high-refresh display).

### Bypassing ConPTY: Neovide and WSL2

- **Neovide**: renders directly with Skia/Direct3D and hardware VSync synced to your display's native refresh rate, bypassing ConPTY completely while keeping smooth animations ([installation](installation.md#first-start), [UI](features/ui.md#neovide)).
- **WSL2**: for Linux-speed process spawning and toolchains (`git`, `clangd`, `make`, `rg`), open Neovim inside WSL2 directly from host Windows via `:Wsl` (`<leader>fw`) using either host Neovide or `nvim --remote-ui` ([WSL connection](features/util.md#wsl-connection)).
