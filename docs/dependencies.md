# Dependencies

Everything this configuration uses: how much it needs each one, and who installs it. `:FeatureStatus` shows what a machine lacks. Install commands per system: [installation](installation.md).

## Levels

| Level | Meaning |
|---|---|
| Required | Without it the configuration does not start, or an error shows at every start. |
| Recommended | It starts; a tool used in most sessions is missing (grep, file search, icons, most Mason packages). |
| Feature | One feature or language only. Everything else works, and `:FeatureStatus` names what is missing. |
| Development | Only for checking and testing this repository. |

## Installers

| Installer | Installs | When |
|---|---|---|
| You | the programs in [system programs](#system-programs) | before the first start |
| lazy.nvim | the [plugins](#plugins), at the commits in `lazy-lock.json` | first start; `:Lazy` (dashboard `l`) |
| Mason | the [Mason packages](#mason-packages): servers, formatters, linters, debug adapters | first start, in the background; `:Mason` |
| nvim-treesitter | the [parsers](#parsers), built here | first start; `:TSUpdate` |

## System programs

### Required

| Program | For |
|---|---|
| Neovim 0.12 or later | everything (0.11.2 starts with a notice; older is refused by LazyVim) |
| `git` | lazy.nvim and the plugins |
| `tree-sitter` CLI, 0.26.1 or later as nvim-treesitter asks (not npm's), and a C compiler (`cc`, `gcc`, `clang` or `cl`) | building the parsers; without them LazyVim reports an error at every start |
| `curl`, `tar` | parser and Mason downloads |
| network access | the first start |

### Recommended

| Program | For |
|---|---|
| `rg` (ripgrep 14 or later) | grep pickers, search and replace (grug-far), ripgrep code search |
| `fd` (or `fdfind`) | file pickers |
| `wl-clipboard`, or `xclip` or `xsel` | the system clipboard on Linux (Wayland, X11); Windows and macOS need nothing |
| a Nerd Font | icons (Neovide's profile uses CaskaydiaCove Nerd Font Mono) |
| `unzip`, `gzip` | Mason packages from GitHub releases |
| Node.js with `npm` | Mason's npm packages |
| Python 3 with `venv` | Mason's PyPI packages |
| `lazygit` | LazyVim's `<leader>gg` |

### Feature

| Feature | Programs | Systems |
|---|---|---|
| C, C++ and assembly navigation beside clangd | `cscope`, Universal Ctags, GNU Global, `rg`, each for what it finds | all (Windows: cscope registered by path) |
| Code search | `cscope`, `ctags`, GNU Global, `clangd`, `rg` or `fd`, each for its own tool | all |
| CUDA in clangd | the CUDA toolkit (`CUDA_PATH` or `nvcc`) | all |
| Visual Studio projects | Visual Studio 2026 or its Build Tools, with the C++ tools (MSBuild, found through `vswhere`); a `clangd` as new as that toolset's C++ library asks for | Windows |
| Debugging C, C++ and assembly | `gdb` 14 or later with Python | Linux; Intel macOS, codesigned |
| | `lldb-dap` (Xcode 16 tools), else Mason's `codelldb` | macOS, Windows |
| JavaScript in a browser under the debugger | Chrome or Edge (`pwa-chrome`, `pwa-msedge`) | all |
| Foreign architectures | `qemu-<arch>` and a gdb for the target (`<triple>-gdb` or `gdb-multiarch`) | Linux |
| kbuildlab guests | [kbuildlab](https://github.com/yugeun-song/kbuildlab); [gdbtools](https://github.com/yugeun-song/gdbtools) optional | Linux |
| Korean input switch and marks | `fcitx5`, `fcitx` or `ibus`; `dbus-monitor` and `dbus-send` (dbus) for marks that follow at once and for IBus | Linux |
| | nothing: `osascript` comes with the system | macOS |
| | Visual Studio's `cl` (builds the helper), else `im-select.exe` | Windows; WSL: `im-select.exe` |
| WSL connection | WSL with Neovim in the distribution, Visual Studio's `cl` (builds the bridge); Neovide for its GUI mode | Windows |
| Window raise for `scripts/open-at.lua` | `hyprctl`, `swaymsg`, `niri`, `kdotool` or `xdotool` | Linux desktops |
| | `osascript` | macOS |
| | the IME helper, else PowerShell | Windows |
| Open Folder | `spf` (superfile) or `yazi` | all |
| Picker history and frecency in SQLite (else a plain file) | the SQLite library; on Windows Snacks downloads `sqlite3.dll` | all |
| GUI | Neovide | all |
| Discord Rich Presence | the Discord app | all |
| Man page highlighting | `man` | Linux, macOS |
| Python | `ruff` (server, lint, format) | all |
| Rust | `cargo` and `rustc` (rustup) | all |
| Haskell | `ghc`, `cabal`, `haskell-language-server`, `hlint` (GHCup) | all |
| Common Lisp | `sbcl`; `ocicl` (lint, and installs alive-lsp) | all |
| Racket | `racket` | all |
| Ruby | `ruby` (Mason's gems), Bundler (ruby-lsp), `irb` (REPL) | all |
| Lean | `elan` | all |
| C# | the .NET SDK 10 or later, which fetches the server | all |
| Blood | `blood` (server; its release names the parser's) | all; parser: Linux, macOS |
| Elixir | `elixir` (Expert, ElixirLS) | all |
| Erlang | `erl` (elp) | all |
| Java and Kotlin | a JDK (jdtls, kotlin-lsp, detekt, ktlint) | all |
| Julia | `julia` (julia-lsp) | all |
| fish | `fish` (`fish_indent`, lint) | all |

### Development

| Program | For |
|---|---|
| `stylua`, `lua-language-server`, `taplo`, `rumdl`, `clang-format` (21 or later) | `scripts/check_repository.lua` (PATH, else Mason's) |
| `podman` (rootless) | `tests/containers/run.sh`, `tests/korean_input/run.sh` |
| `script` (util-linux) | `tests/managed_paths/run.sh` |
| `ctags`, `cscope`, GNU Global, `clangd`, `rg` | `tests/code_navigation/check.lua`, each for its steps (SKIP without) |
| PowerShell and Visual Studio | `tests/windows_ime_helper/run.ps1`, `tests/windows_wsl_bridge/run.ps1` |
| Visual Studio 2026; `clangd` | the MSBuild steps and the clangd steps of `tests/msvc_compile_database/check.lua` (SKIP without) |

## Plugins

Installed by lazy.nvim. Loads on: the event, filetype, command or key that loads it (`start`: at startup).

| Plugin | For | Loads on |
|---|---|---|
| lazy.nvim | plugin manager | start |
| LazyVim | the base distribution | start |
| snacks.nvim | pickers, dashboard, notifications, explorer | start |
| markview.nvim | Markdown rendered in place | start |
| neov-ime.nvim | IME preedit | start, Neovide only |
| which-key.nvim | key hints | VeryLazy |
| lualine.nvim | statusline | VeryLazy |
| bufferline.nvim | buffer tabs | VeryLazy |
| noice.nvim, nui.nvim | messages and command line | VeryLazy |
| flash.nvim | jump by label | VeryLazy |
| mini.ai | text objects | VeryLazy |
| mini.pairs | auto pairs | VeryLazy |
| ts-comments.nvim | comment strings | VeryLazy |
| gitsigns.nvim | git signs and hunks | first file; after the first screen when Neovim starts with one |
| nvim-lspconfig, mason-lspconfig.nvim | language server configurations | first file; after the first screen when Neovim starts with one |
| mason.nvim | Mason packages | with nvim-lspconfig, `:Mason` |
| nvim-treesitter | parsers and highlighting | first file, else VeryLazy |
| nvim-treesitter-textobjects | tree-sitter motions | VeryLazy |
| nvim-ts-autotag | HTML and JSX tags | first file of a type with tags |
| nvim-lint | linting | first file |
| todo-comments.nvim | TODO highlights | first file |
| persistence.nvim | sessions | first file read |
| blink.cmp, friendly-snippets | completion, snippets | Insert mode, command line |
| conform.nvim | formatting | first save, `:ConformInfo` |
| nvim-hlslens | search count | first search |
| mini.icons | icons | first use |
| mini.files | file explorer | its keys |
| trouble.nvim | diagnostics lists, the statusline's symbols | VeryLazy, with lualine |
| grug-far.nvim | search and replace | its key, `:GrugFar` |
| cscope_maps.nvim, telescope.nvim, plenary.nvim | cscope, the picker of `<leader>i`, code search and assembly navigation | `<leader>i` keys, `:Cscope`, code search, several hits of `gd` or `gr` in assembler |
| nvim-dap, nvim-dap-view, nvim-dap-disasm | debugger and its panels | debug keys, `:Dbg*` |
| nvim-dap-python | Python tests under the debugger | its keys |
| rustaceanvim | Rust | Rust files |
| haskell-tools.nvim | Haskell | Haskell and Cabal files |
| lean.nvim | Lean | Lean files |
| lazydev.nvim | Neovim's Lua API in lua_ls | Lua files |
| baleia.nvim | ANSI colours in the gdb console | `:BaleiaColorize`, the console |
| tokyonight.nvim, catppuccin, kanagawa.nvim, gruvbox-material | colorschemes besides spaceduck-remix | `:colorscheme` |

## Mason packages

Installed by Mason on every system with a build; with none, a program of the same name on PATH serves. "Needs" is what it needs on PATH to install or run; on Windows a package whose runtime is missing is not installed ([language servers](features/lsp.md#mason-packages)). Mason installs a package once and does not update it: `:Mason` (`U`), or `:MasonInstall <name>`, brings the registry's current version.

| Package | For | Needs |
|---|---|---|
| clangd | C, C++, CUDA, assembly server | |
| clang-format | C and C++ formatting (17 or later where the project has no `.clang-format`) | Python 3 |
| codelldb | LLDB debugging (macOS, Windows, Rust) | |
| lua-language-server | Lua server | |
| stylua | Lua formatting | |
| rust-analyzer | Rust server (through rustaceanvim) | |
| ty | Python server | Python 3 |
| debugpy | Python debugging | Python 3 |
| vtsls | JavaScript and TypeScript server | Node.js |
| oxlint | JavaScript and TypeScript lint | Node.js |
| oxfmt | JavaScript, TypeScript, CSS, HTML and JSON formatting | Node.js |
| js-debug-adapter | JavaScript and TypeScript debugging | Node.js |
| html-lsp | HTML server | Node.js |
| css-lsp | CSS server | Node.js |
| json-lsp | JSON server | Node.js |
| yaml-language-server | YAML server | Node.js |
| yamllint | YAML lint | Python 3 |
| taplo | TOML formatting | |
| rumdl | Markdown lint | |
| bash-language-server | shell server | Node.js |
| shellcheck | shell lint (through bash-language-server) | |
| shfmt | shell formatting | |
| awk-language-server | awk server | Node.js |
| docker-language-server | Dockerfile server | |
| wasm-language-tools | WebAssembly text server | |
| jdtls | Java server | a JDK |
| kotlin-lsp | Kotlin server | a JDK |
| detekt | Kotlin lint | a JDK |
| ktlint | Kotlin lint | a JDK |
| expert | Elixir server | Elixir |
| elixir-ls | Elixir debugging (its debug adapter) | Elixir |
| elp | Erlang server | Erlang |
| julia-lsp | Julia server | Julia |
| ruby-lsp | Ruby server | Ruby, Bundler |
| rubocop | Ruby lint and format (its own server) | Ruby |
| rdbg | Ruby debugging | Ruby, a C compiler |

Not from Mason: `ruff` (PATH), haskell-language-server (GHCup), alive-lsp (ocicl), the C# server (`dotnet tool exec`), Blood's (`blood lsp`), and the second clangd for assembler (`clangd_asm`, the same `clangd`).

## Parsers

Built by nvim-treesitter with the `tree-sitter` CLI and a C compiler: asm, awk, bash, c, c_sharp, commonlisp, cpp, css, cuda, devicetree, diff, dockerfile, eex, elixir, erlang, git_config, git_rebase, gitattributes, gitcommit, haskell, heex, html, java, javascript, jsdoc, json, julia, kconfig, kotlin, linkerscript, lua, luadoc, luap, make, markdown, markdown_inline, printf, python, query, racket, regex, ruby, rust, toml, tsx, typescript, vim, vimdoc, xml, yaml; blood where its toolchain is installed.

On Windows, `:TSUpdate` cannot delete a parser DLL a running Neovim has loaded; nvim-treesitter leaves it as `<lang>.so<number>`, and once the number prints as `2.96e+14` it lists the copy as a language (`Parser not available for language "markdown.so2"`). Each start deletes those copies in the background (`lua/plugins/treesitter.lua`); one another Neovim still holds goes at a later start.
