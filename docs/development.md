# Development

The rules every change follows, and how to check and test one.

## Goals

1. **Heavy yet light.** Many features, little cost: each loads when needed and is released when unused, stays fast, hardcodes next to nothing, and takes what it needs from official, verifiable sources.
2. **Windows never costs Linux or macOS.** Windows work sits behind `has("win32")`; it must not slow down or degrade the other systems ([lazy loading](structure.md#lazy-loading)).

## Naming and style

- Names say what a thing does and are intuitive first. Long is fine; a name that is already clear is not lengthened.
- Lua files and modules are snake_case and named by what they do, in LazyVim's categories: a spec at `lua/plugins/<category>/<name>.lua`, its code at `lua/features/<category>/<name>.lua` or in `lua/features/<category>/<name>/` ([structure](structure.md)).
- Comments are compact and appear only where the code alone is unclear or a judgment was made; they say why.
- One comment syntax per file; in C that is `//`.
- Lua: StyLua (`stylua.toml`: 2 spaces, 120 columns). A blank line follows a statement that spans several lines and a run of `local` declarations, and precedes `return`.
- C (`native/windows_ime_helper.c`, `native/windows_wsl_bridge.c` and their tests) is built by Visual Studio's `cl` (MSVC) with the command in `lua/features/util/windows/native_build.lua`, which clangd reads too ([languages](features/lang.md#msvc-toolchain)); clang targeting MSVC only checks it in the tests. It follows Microsoft's Windows layout (`native/.clang-format`, clang-format 21 or later):
  - braces on their own line, and on every body;
  - globals `g_`, file-static globals `gs_`;
  - booleans named with a be-verb (`isCrashed`);
  - `++i`, `while (1)`, `{ 0 }` with spaces;
  - each function leaves through one `Cleanup` exit that frees what it acquired and wipes what it filled.
- Markdown passes rumdl with `.rumdl.toml` (line length, MD013, is not checked).

## Checking the repository

`nvim -l scripts/check_repository.lua [--fix] [--verbose]` runs these steps:

| Step | Checks | `--fix` |
|---|---|---|
| `blank-lines` | the Lua blank-line rule above, read through tree-sitter | inserts the lines |
| `stylua` | `stylua --check .` | `stylua .` |
| `lua_ls` | `lua-language-server --check` at Warning, with Neovim's runtime and the installed plugins as library | |
| `taplo` | `taplo fmt --check` on the tracked `*.toml` | `taplo fmt` |
| `rumdl` | `rumdl check .` | `rumdl fmt .` |
| `clang-format` | `--dry-run --Werror` with `native/.clang-format` on the tracked `*.c` | `-i` |
| `credits` | `scripts/update_credits.lua --check` | `--write` |

Each tool comes from PATH, else Mason's `bin`; a missing tool prints `skip`. A FAIL prints its findings and ends with exit code 1; `--verbose` prints every step's output.

## Credits

`nvim -l scripts/update_credits.lua --write` rewrites the block between `<!-- credits:start -->` and `<!-- credits:end -->` in [credits](credits.md): plugins from `lazy-lock.json` and their LICENSE files, Mason packages from every spec in `lua/plugins/`, LazyVim's defaults and Mason's registry, and the script's own lists (code taken in, programs run, the closing notes). `--check` fails when the block is out of date. Without the plugins installed or Mason's registry downloaded it prints `skipped`.

## Tests

No CI: every test runs by hand.

### All at once

`nvim -l tests/run.lua [--jobs N] [--containers] [--list] [TEST...]` runs every test this system can run, the repository check included, and prints PASS, FAIL or SKIP for each, a failure with its output; the exit code is 1 when one failed. About two minutes on Linux.

- As many tests run side by side as cores and free memory allow, up to four; `--jobs` sets the number.
- `--list` shows the names and what this system skips. Names run only those tests.
- `--containers` adds the nine distributions below: large downloads, and long.
- On Windows it builds and tests the native programs too. The IME helper's test switches the foreground IME to English and raises a window, so it runs alone, at the end.
- `startup` starts the whole configuration, opens files and runs every health check. `:FeatureStatus` alone shows what a system lacks, not whether the features work.

No test covers debugging sessions, how the colorscheme and the keystroke display look, Discord Rich Presence with a running Discord, or macOS' input sources.

### Containers (Linux host)

`sh tests/containers/run.sh [--keep] [--rebuild] [DISTRIBUTION...]` tests the configuration in official distribution images through rootless podman: arch, debian (stable), ubuntu (LTS), fedora, rocky (10), opensuse (Tumbleweed), void, nixos, gentoo.

1. Host, once per lockfile: the official Neovim 0.12.6 build (SHA-256 checked), the locked plugins and their parsers, in an isolated directory.
2. Per distribution, with network: its Neovim and test tools, a test user, the official build (not on NixOS) and the plugins, kept as `localhost/nvim-config-test/<name>:prepared`. Gentoo uses the official build only.
3. Per distribution, without network: `tests/managed_paths/run.sh --installed` for each Neovim, and `startup_check.lua`: the whole configuration opens C, assembler, Python, Markdown and Lua files and runs every health check, with no error message, error notification or failed check. Neovim before 0.11.2 must be refused with LazyVim's message.

Only this command starts it. When it ends or is interrupted it removes everything of these tests by default: the containers and images labelled `org.nvim-config.test=containers`, the official images it pulled, the host directory, its records and logs. `--keep` keeps them (a later run reuses a prepared image while `lazy-lock.json` is unchanged; `--rebuild` prepares again), and `--clean` removes them later. Images that were there before, and anything without the label, are never touched. Each prepared image keeps its base image's digest as a label, and the summary shows it: the tags follow the newest release, so the digest says which build was tested. Signatures are not checked: on 2026-11-11 openSUSE published a cosign signature for its image, the three Docker Official Images carried Docker's build provenance, and the other five neither. podman is the only engine: it needs no root daemon, and its policy can check cosign signatures, while Docker's Notary signatures no longer matched those images' current builds. The runs stay offline, without new privileges, under memory and process caps, with the repository mounted read-only. Logs, kept only with `--keep`: `${XDG_STATE_HOME:-~/.local/state}/nvim-config-container-tests/logs/<run>/`.

### Managed paths

`tests/managed_paths/check.lua` holds each Neovim to its directory rules and `lua/features/util/managed_paths.lua` to what it lists and what a reset removes and keeps. Every variant runs in a throwaway root that `HOME` and every directory point into; nothing outside it is removed.

| Command | System | Runs |
|---|---|---|
| `sh tests/managed_paths/run.sh [--release] [--flatpak ID] [NVIM...]` | Linux, macOS | variants default, xdg, appname, appname-nested, flatpak-sim, overlap, nested; then the reset's question, piped (nothing removed) and typed through `script(1)` (removed). `--release` adds the official 0.12.6 build, SHA-256 checked (skipped where it cannot run, such as NixOS or musl); `--installed` the user's real layout, only inside the containers of `tests/containers/run.sh`; `KEEP_ROOT=1` keeps the root. |
| `powershell -ExecutionPolicy Bypass -File tests\managed_paths\run.ps1 [-Nvim nvim] [-KeepRoot]` | Windows | the same variants without flatpak-sim; only the piped answer, since typing needs a console |

### MSVC compile database

`nvim -l tests/msvc_compile_database/check.lua` runs on any system, in a throwaway root:

- everywhere: how a cl command line is split and becomes a clangd entry, how a solution configuration's projects are read, how a configuration is chosen, which `.sln`, `.slnx` or `.vcxproj` a file's database comes from (no further up than a repository's root; outside one, a solution further up only when it lists the project), and how a database it wrote is known again by its fingerprint; which `cl` command each native source and test gets ([languages](features/lang.md#msvc-toolchain)) and which clangd gets them;
- on Windows with clangd: that clangd reads `native/*.c` without a diagnostic, and its background index reaches every test of them, none open (clangd keeps this index in its own cache directory);
- on Windows with Visual Studio, through MSBuild for real: solutions the test writes itself (`.sln` and `.slnx`, under a directory named with a space, Korean and `&`) must resolve `$(SolutionDir)`, read the solution's `x86` as the projects' `Win32`, refuse a configuration the solution has not, name a toolset or Windows SDK version that is not installed, keep the other projects' entries when one cannot be loaded, be rebuilt on opening a file only when behind, leave a database that would say the same untouched, rebuild unasked only the database it wrote, and name one it replaces by hand. A unity build, C++20 modules and C++/CLI with a project and a COM reference (where Visual Studio's C++/CLI support is installed) must leave nothing beside a project or in its `$(IntDir)` and `$(OutDir)`, and list their own sources. clangd, when there is one, must read a source of them without a diagnostic. Elsewhere these steps print SKIP.

### Focus events

`nvim -l tests/focus_events/check.lua` runs on any system: nothing may work or wait inside a `FocusLost` or `FocusGained` autocmd, where Neovim drops the next focus event ([why](troubleshooting.md#caveats)). It holds the deferred lazy.nvim update check to that.

### Concurrent start

`nvim -l tests/concurrent_start/check.lua` runs on any system where Neovim loads this repository as its configuration, in about 20 s: four Neovims start at the same moment on an empty cache and state, twice, as after an update of the plugins. Each must pass `tests/containers/startup_check.lua`. It covers the two corrections of Neovim at the top of `init.lua`: for a directory that another Neovim makes at the same moment, and for a cache file that it is still writing.

### Code navigation

`nvim -l tests/code_navigation/check.lua` runs on any system in about 15 s, without the plugins, on small projects in a throwaway root. A step whose tool is missing prints SKIP.

1. `gd`, `gr` and `K` in assembler and in inline assembly for x86-64, AArch64 and RISC-V, with no index, `tags`, `cscope.out` and `GTAGS`.
2. One name that stands for several things, by a compile database in the project and by one that clangd's configuration names: macros of two machines, a macro in two branches of `#if`, labels that macros make, a variable assigned more than once, and other files' own static functions, labels and members of the same name. The command holds a gcc option that clang refuses; clangd must survive reading a file again.
3. The indexes after files were deleted, added and edited: no hit may be in a file that is gone, each must be on the line as it is now, and `gr` must list the files that came since.
4. clangd with files that change behind it (references, definitions, headers saved or not, symbols, a function that moved to a file clangd does not know), and three programs that define the same names.

### Coding style

`nvim -l tests/coding_style/check.lua` runs on any system in about 2 s, without the plugins, in a throwaway directory. A C-family file with no `.clang-format` above it must get the style of `styles/c_family/`: its options, its indentation while typing and clang-format's result. A project's own `.clang-format` or `.editorconfig` must win, but for the indentation of a `[*]` section. Without clang-format 17 or later those steps print SKIP.

### Configuration fuzz

`nvim -l tests/config_fuzz/run.lua [--seed N] [--steps N]` (300 steps, about a minute) runs on any system where Neovim loads this repository as its configuration:

1. The mapping recorder against its own edge cases, without the configuration: a call recorded twice (`vim.keymap.set` calls `nvim_set_keymap`), its own frames or a tail call named as the caller, a wrapper installed twice, an error reworded or a failed call remembered, the depth left raised, an error of the recorder's own reaching the call it watches, `<leader>z`/`<Space>z` and `<c-b>`/`<C-B>` taken as two keys, a buffer's mappings outliving it, a plugin's helper setting the configuration's own function taken for a conflict, an input method switch let through with no UI, a command started in a libuv callback, or a command started calling into the configuration.
2. A headless Neovim with the whole configuration takes a seeded random series of edits, typing (Hangul too), windows, tabs, buffer deletions, focus changes, resizes, writes, files changed on disk, language server requests, `:terminal` and plugin loads, on samples under a path with a space, Hangul and `&`. After each step: no Lua error, no error notification (a language server's own message, `LSP[name] ...`, is told and not counted), no input method switch, no language server on a buffer without a file. Then every plugin loads and the same work runs four times: autocmds, mappings, libuv handles, clients, buffers, namespaces or commands growing each time fail. Last, the mappings: two files of the configuration setting one key, a plugin setting one of its keys, or Vimscript replacing one fail.

A failure prints the steps before it and the seed that repeats it. Nothing of the configuration's state is written (no ShaDa, session, undo or swap file), and lazy.nvim checks no remote.

### Korean input on Linux

`sh tests/korean_input/run.sh [--keep] [--rebuild] [--seed N] [CASE...]` runs the switch to English and the `한`/`EN` mark against real IBus and fcitx5 in rootless podman containers, so the host's input method is never touched. It needs an x86_64 Linux host.

| Case | Checks |
|---|---|
| `ibus` | the mark follows the Hangul key within a second; the switch on leaving Insert and on regaining the focus, with the Hangul key still working after it; the user's keyboard layout is kept |
| `ibus_settings` | `vim.g.ibus_english_engine`, ibus-hangul's own settings, and which input method is taken with both installed |
| `ibus_faults` | the engine, `dbus-monitor` or the daemon dies or hangs: the mark goes instead of showing its last value, comes back, a failed switch is told once, and fcitx5 is not started |
| `ibus_random` | random keys, mode changes, focus changes and faults for 45 s: the mark may be empty, never wrong. `--seed` repeats a run |
| `fcitx5` | the mark and the switch, fcitx5 hanging, dying, or without a focused window; how often it is asked, with a tray and without; Caps Lock from stand-ins for a keyboard's light: on, off, unplugged, back under another number, and another driver's |

A small client with the focus stands in for the terminal's window; a real keyboard, terminal and desktop are not part of it. Building the image needs the network, the cases run without it. At the end the image is removed, and the Arch image if the script pulled it; `--keep` keeps both, `--clean` removes them.

### Windows IME helper

`powershell -ExecutionPolicy Bypass -File tests\windows_ime_helper\run.ps1 [-FuzzSeconds 60] [-Nvim nvim]` builds and runs every test in a temporary directory and prints PASS, FAIL or SKIP per step:

- clang-format with `native/.clang-format`;
- `cl /W4 /WX /sdl /analyze`, clang `-Wall -Wextra -Werror` and `--analyze`;
- the preprocessor guards: Linux, macOS, MinGW, 32-bit and ARM64 targets must fail;
- `unit.c` (C unit tests) and `test.lua` (Neovim-driven; it switches the foreground IME to English and raises a window) under AddressSanitizer;
- `bridge.lua`, the Lua side's tests, which also run alone on any system, each in a throwaway root: `nvim -l tests/windows_ime_helper/bridge.lua`;
- `fuzz.c`, a libFuzzer target over the parsers.

It needs Visual Studio 2022 or later with the C++ tools and enters a Developer PowerShell itself. Without clang or clang-format those steps are SKIP.

### Windows WSL bridge

`powershell -ExecutionPolicy Bypass -File tests\windows_wsl_bridge\run.ps1 [-FuzzSeconds 60] [-Nvim nvim]` builds and runs every test of `native/windows_wsl_bridge.c` and its Lua side in a temporary directory:

- clang-format, `cl /W4 /WX /sdl /analyze`, clang `-Wall -Wextra -Werror` and `--analyze`, and the five cross-target preprocessor guards;
- `unit.c` (C unit tests, including `CommandLineToArgvW` round-trips) and `test.lua` (Neovim-driven caller/input rejections) under AddressSanitizer;
- `lua_check.lua` (distro parser, path/argument validators, `wt.exe` base64 escaping, WSL IME bridge discovery and container isolation, dynamic path/tool fallbacks, zero-cost Linux/macOS spec checks), which also runs alone on any system: `nvim -l tests/windows_wsl_bridge/lua_check.lua`;
- `fuzz.c`, a libFuzzer target over the validators and Win32 argument quoting.
