# Editor

Editing, Korean input, code search and the key cheat sheet. Specs: `lua/plugins/editor/`, `lua/plugins/formatting.lua`, `lua/plugins/linting.lua`; code: `lua/features/editor/`, `lua/config/options.lua`, `lua/config/keymaps.lua`.

## Editing

Options, motions, the file explorer, formatting, linting, following changes on disk, Open Folder and opening files from other programs.

### What it does

- **Options**: absolute line numbers, `tags = "./tags;"` (searched upward from the buffer, never from the working directory), a bar cursor in Insert mode, no modelines, no swap files (so no swap recovery), `h`, `l` and the arrows wrap across lines; the node, perl and ruby providers are off. A new file is UTF-8 with LF on every system (Windows' default is CRLF), except one that only Windows programs read, which gets CRLF: batch files (cmd.exe misreads labels and `GOTO` in an LF one), `.reg`, `.inf`, Windows Script Host's `.vbs` and `.wsf`, and Visual C++ projects everywhere; `.cmd`, `.rc`, PowerShell scripts, solutions, `.props`, `.targets` and `.natvis` on Windows only, since elsewhere U-Boot, Android, PowerShell 7, the .NET SDK and cpptools read them as their own. On Windows a new PowerShell file is also UTF-8 with a byte order mark: Windows PowerShell 5.1 reads a script without one in the ANSI code page, which garbles its non-ASCII text. A file read keeps its encoding and line ends, and a project `.editorconfig` wins.
- **Indent stops** (`indent_stop_motion.lua`): in leading spaces, `h`, `l` and the arrows (and the arrows in Insert mode) step by `shiftwidth`, as over a tab; `x` and `dl` still take one space.
- **Prose**: `text`, `plaintex`, `typst`, `gitcommit` and `markdown` buffers wrap but keep spell off (`<leader>us` toggles it); `spelllang = en,cjk` leaves Hangul, Han and kana alone. Language servers are detached from `claude-prompt-*.md`, the file Claude Code opens on Ctrl+G.
- **mini.files**: `<CR>` opens a file and closes the explorer, or enters a directory. `m` and `'` set and go to bookmarks as mini.files' own keys do, without passing the directory to `expand()`, which on Linux and macOS runs a `` `command` `` in its name through the shell.
- **Pickers** (`pickers.lua`, `big_files.lua`): the explorer, files and grep include hidden and ignored files, but files and grep skip `.cache` directories; the explorer watches the disk. `<leader>ba` lists every buffer and opens the pick in an editing window. From 5 MiB a file opens as Snacks' `bigfile`.
- **Trouble** (`trouble.lua`): its symbols (`<leader>cs`) and LSP lists (`<leader>cS`) open at the bottom. The line diagnostics on `CursorHold` are in [language servers](lsp.md#line-diagnostics).

### Formatting and linting

Writing a file formats nothing, in any language (`vim.g.autoformat = false` in `lua/config/options.lua`). `<leader>cf` or `:LazyFormat` formats the current buffer; `<leader>uf` turns formatting on writing on until Neovim ends.

| Filetypes | Tool | When |
|---|---|---|
| JavaScript, TypeScript, JSON, CSS, SCSS, Less, HTML | `oxfmt` | format on request |
| TOML | `taplo` | format on request |
| C, C++, CUDA, Objective-C | `clang-format` | format on request |
| Kotlin | `ktlint`; `detekt` only where the project ships `config/detekt/detekt.yml` or `detekt.yml` | lint on read and save |
| YAML | `yamllint` | lint |

clang-format takes a `.clang-format` or `_clang-format` found upward; without one, `styles/c_family/.clang-format`, the coding style of c-programming that every C-family language here follows by default ([C and C++](lang.md#c-and-c)). yamllint takes the nearest `.yamllint`, `.yamllint.yaml` or `.yamllint.yml`, else `$YAMLLINT_CONFIG_FILE` or `~/.config/yamllint/config`, else `relaxed` without line length. Formatters for other languages are in [languages](lang.md).

On Windows, a linter, or a formatter that starts through `cmd.exe`, is not run for a file whose path or folder holds `& | % ^ < > ! "` or a line break; Mason's programs start without `cmd.exe` ([why](util.md#no-cmdexe-between-neovim-and-a-tool)).

### Changes on disk

Every 2 s while Neovim has focus, and on `BufEnter` and `CursorHold`, buffers that reload without a question reload in Normal mode with a notification. A buffer that would ask or pause (unsaved changes, a new or deleted file, `noautoread`) waits for `FocusGained` or `:checktime`. Snacks' `bigfile` buffers are not polled. From Neovim 0.13 on its own file watchers reload such a buffer within a moment, in Insert mode too; the poll then covers file systems that report no changes. An open mini.files re-reads a directory it shows when that changes on disk, unless it holds edits not yet synchronized. `:FsRefresh` (`<leader>uR`) also re-scans every snacks explorer.

### Open Folder

`o` on the dashboard, or `<leader>fo`, opens the highest-ranked installed CLI file manager in a float at the working directory: [superfile](https://superfile.dev/) (`spf`), else [yazi](https://yazi-rs.github.io/) (`yazi`). The priority order and adapter interface live in `lua/features/editor/file_managers.lua`, so other file managers (`nnn`, `lf`, `ranger`, ...) can be added or reordered there.

- Quitting after moving to another folder (`q`, `<Esc>` or `Q` in superfile; `q` in yazi) makes that folder the working directory: the folder being left gets its session saved (as persistence.nvim does on exit), its buffers close and its language servers end, and the new folder's session comes back, else the dashboard beside the explorer, as LazyVim opens a directory. A modified buffer stops the switch.
- The float's footer names the keys that open and cancel. In superfile, `e` opens the item under the cursor: a folder becomes the working directory itself, without entering it first. `E` opens the folder shown, as `q` does.
- `<CR>` on a file opens it, with the working directory at its git root, else its folder. In yazi, `Q` cancels, and a folder selected with `<Space>` and opened with `<CR>` becomes the working directory itself.
- `<Esc>` always reaches the file manager; the float never drops to Normal mode on its own. Closing the float from Normal mode (`<C-\><C-n>`, then `q`) cancels without switching.
- `nvim DIR` and `neovide DIR` start in DIR, with its session, else the dashboard beside the explorer as LazyVim shows a directory; no directory buffer is left (`:e DIR` later still opens the explorer).
- A session is Vimscript that `:mksession` writes and `:source` runs, and `:mksession` writes a line break in a file name so that what follows runs as a command. No session is saved while a buffer's name holds a control character (possible on Linux and macOS), none is saved or loaded under a file name with one (persistence names it after the working directory), and none with a line that ends in a backslash is loaded (`session_guard.lua`).
- Folders opened either way are remembered (the newest 100) and listed by Projects (`p` on the dashboard, `<leader>fp`), the last one opened on top, above the git roots of recent files; picking one switches the same way, except that a folder without a session gets the file picker over the dashboard, as LazyVim's Projects does.

Without a working configured file manager (`spf` or `yazi`) on PATH, Open Folder is disabled (neither the dashboard entry nor `<leader>fo` exists); an installed one that cannot run or lacks the flags Open Folder needs is skipped for the next one. Projects still works.

### Opening from other programs

A Neovim or Neovide with a UI records its RPC address (`v:servername`) under `running_instances/<pid>` in this configuration's `stdpath("run")` directory (`stdpath("state")` without `$XDG_RUNTIME_DIR`) when its UI attaches or gains focus, and removes it on exit.

`nvim -l scripts/open-at.lua FILE [LINE [COLUMN]]` sends FILE to the most recently focused instance, puts the cursor on LINE and COLUMN, and raises the window of its nearest ancestor that owns one. FILE opens with `:drop` in an editing window (current, else last used; never a float, terminal, explorer or picker), or in a new window at the right. With no instance it starts `neovide -- +LINE FILE`, never a `neovide` of the current directory. Nothing listens on TCP: an instance started with a TCP address (`--listen host:port`) is sent nothing, but the reset still counts it as running. On Windows an instance is sent the file only when its pipe is served by that instance's process, run as this user (`util/windows/pipe_peer.lua`): another account can create the pipe name of an instance that has gone.

The raise goes by process id: the windows of one kitty process or foot server share it, so a sibling may come forward, and inside tmux none does.

| Desktop | Window raise through |
|---|---|
| Hyprland | `hyprctl` |
| Sway | `swaymsg` |
| niri | `niri` |
| KDE | `kdotool` |
| X11 | `xdotool` |
| macOS | `osascript` |
| Windows | the [IME helper](util.md#windows-ime-helper)'s `raise-window`, else PowerShell |
| GNOME on Wayland | none: no program may raise a window, so the file opens without it |

heaptrack_gui, Settings > Code Navigation > Custom: `nvim -l <home>/.config/nvim/scripts/open-at.lua %f %l %c`. heaptrack starts it without a shell, so the path must be absolute.

### Keys and commands

| Command | Does |
|---|---|
| `:FsRefresh` | Reload changed buffers and refresh the snacks explorer and mini.files (`<leader>uR`) |

Keys: [keymaps](../keymaps.md#general).

### What it needs

`spf` (superfile) or `yazi` for Open Folder; the window tool of the desktop for the raise; `oxfmt`, `taplo` and the linters from Mason ([Mason packages](lsp.md#mason-packages)), `clang-format` from Mason or the system. A linter whose program is missing is skipped without a message; `:checkhealth` names what is missing.

### Systems

Everything works on Linux, macOS and Windows. The window raise needs one of the tools above; GNOME on Wayland offers none.

## Korean input

Korean input without leaving Normal mode in Hangul.

### What it does

- **`langmap`** maps the Dubeolsik jamo to their QWERTY keys, so Normal-mode keys typed in Hangul mode work.

- **English on leaving Insert.** On `InsertLeave` and `FocusGained` the IME is set to English, never to Korean, and never while another program has the focus or no UI is attached (the switch acts on the foreground window, which a headless Neovim does not have). Tools are tried in order; a failing one hands over to the next, and the last working one goes first:

  | System | Tools, in order |
  |---|---|
  | Linux | `fcitx5-remote -c`, `fcitx-remote -c`, IBus (below); only IBus where it is the input method |
  | macOS | `/usr/bin/osascript`, to the English layout used last |
  | Windows | the [IME helper](util.md#windows-ime-helper)'s `ime-english`, which keeps the keyboard layout; else `im-select.exe 1033` |
  | WSL | `windows_ime_helper wsl-watch-input-state` (bound to the host UI under `:Wsl`, else `self`), else `im-select.exe 1033` |

  macOS needs nothing installed: its own `/usr/bin/osascript` selects the English layout used last (ABC, U.S., Dvorak and so on), so there is no layout to configure; type once in another English layout to change it. At least one must be enabled under System Settings > Keyboard > Input Sources. No other program is looked up on PATH. When macOS refuses the switch, Neovim says why once; one that takes longer than 3 s counts as failed. `:FeatureStatus` asks macOS for the current input source and the English layout, and shows its error if it does not answer.

  On Linux and macOS a switch that worked and then fails is reported once.

  On Windows the switch is a line to the running indicator watcher's stdin, starting no process.

  With both installed, `XMODIFIERS`, `GTK_IM_MODULE` and `QT_IM_MODULE`, in this order, say which one the session uses. When none names one, it is IBus if only IBus runs, else fcitx5. `fcitx5-remote` never runs in an IBus session: D-Bus would start fcitx5 for it, and that ends IBus.

  ibus-hangul keeps Hangul and English as two modes inside its one engine. The switch starts that engine anew, in its English mode, so the Hangul key still works afterwards. An `xkb:` layout is left as it is. Any other engine, and a `hangul` engine set to start in Hangul or to have no English mode, is replaced by `xkb:us::eng`; the desktop's own shortcut brings it back. `vim.g.ibus_english_engine`, set before the start, names an engine to use in every case.

- **foot**: its private IME mode sequence (through `nvim_ui_send`) keeps the IME on only in Insert mode.

- **Statusline**: `󰬈 CAPS` while Caps Lock is on, and `한`, `EN` (Caps Lock on) or `en`; no IME mark while the input method does not answer. `vim.g.caps_state` and `vim.g.im_state` hold the same. Every reader pauses while Neovim is unfocused.

  | System | Caps Lock | IME |
  |---|---|---|
  | Linux | `/sys/class/leds/*capslock*/brightness` (`input*::capslock` first), every 50 ms: the LED sends no event an ordinary account may read | `fcitx5-remote -n` when fcitx5 signals a change, on Insert enter and leave, focus and idle, and every second; or IBus' signals |
  | macOS | one `osascript` process reads both every 50 ms and prints changes | |
  | Windows | one `windows_ime_helper watch-input-state` process reports both on each change | |
  | WSL | one host `windows_ime_helper wsl-watch-input-state` process reports both on each change | |

  The statusline is redrawn as soon as a mark changes. fcitx5's signal is the one that updates its tray icon, read through `dbus-monitor` with a match that lets only this signal through, so no typed text is seen. Without a tray (or `dbus-monitor`) fcitx5 sends none; then `fcitx5-remote` is asked every 100 ms instead. `dbus-send` tells whether there is a tray, at the start and whenever Neovim regains the focus; in between, the first change without a signal does.

  IBus tells its engine and mode through signals on its own bus, read by one `dbus-monitor` while Neovim has the focus. That bus carries typed keys too; the matches let only the engine's and the mode's signals through. ibus-hangul cannot be asked for its mode, so the mark is empty from the start of Neovim until the mode first changes.

  A mark that cannot be confirmed is removed rather than left at its last value. `fcitx5-remote` gets one second to answer. No signal tells of a dead IBus engine or a daemon that hangs, so IBus is asked for its engine every second, and `dbus-monitor` has to show that question: this checks every part a signal passes. When a part fails, the mark is removed within about 3 seconds and the watcher starts anew, first after 2 seconds, then at growing intervals up to 32.

### Neovide

[neov-ime.nvim](https://github.com/sevenc-nanashi/neov-ime.nvim) draws the IME preedit in the buffer, only under Neovide. fcitx5 answers every cursor move with an empty preedit, and neov-ime re-sets the cursor on each one, which made `$` forget the end of the line on the next `j` or `k`; only an empty preedit that ends a composition reaches it.

### Keys and commands

None. The langmap and the switch load at start, so keys typed during startup are mapped; the indicators start with the statusline (`VeryLazy`), and read only while a UI is attached. ChKeys shows `한` too ([UI](ui.md)).

### What it needs

| System | Switch | Indicators |
|---|---|---|
| Linux | `fcitx5`, `fcitx` or `ibus` | `fcitx5-remote`, or `ibus`, `dbus-monitor` and `dbus-send`; the sysfs Caps Lock LED |
| macOS | nothing to install | nothing to install |
| Windows | Visual Studio's `cl`, to build the helper; else `im-select.exe` | the helper |
| WSL | `windows_ime_helper` (built on host Windows) or `im-select.exe` | `windows_ime_helper` (built on host Windows) |

### Systems

| Part | Linux | macOS | Windows |
|---|---|---|---|
| `langmap` | yes | yes | yes |
| English on leaving Insert | yes | yes | yes |
| `한`/`EN` indicator | fcitx5 and IBus (fcitx4 has none) | yes | yes |
| Caps Lock indicator | yes | yes | yes |

Under WSL both the indicators and the switch run through the Windows host's `windows_ime_helper` (without requiring `appendWindowsPath=true`), falling back to `im-select.exe` for the switch; Linux containers running on a WSL2 kernel use the Linux backends instead. `langmap` assumes the Dubeolsik layout.

Over SSH (`SSH_CONNECTION` or `SSH_TTY`) the switch and the indicators are off: they would act on the remote host's IME. foot's sequence still works.

## Code search

Search by a typed pattern instead of the word under the cursor (`code_search/`). `<leader>i/` or `:CodeSearch`: pick a tool this buffer supports, a query kind if it has several, then type the pattern (empty cancels). Hits open in the `<leader>i` Telescope picker; `<C-t>` returns.

| Buffer | Tools |
|---|---|
| C, C++, CUDA, assembly (`.S` `.s` `.asm`), linker scripts, headers | clangd, cscope (nearest `cscope.out`), ctags (`'tags'`), gtags (nearest `GTAGS`), ripgrep |
| Other files | attached language servers that answer workspace symbols, by name; ripgrep |
| No file | ripgrep from the working directory |

- cscope takes the `<leader>i` kinds (`s g c d t e f i a`) through `:Cscope find`; gtags takes definition, reference, symbol, grep and path.
- ripgrep searches `<leader>/`'s root with its settings and skips index files. Without `rg`, fd searches file names.
- The hits of an index are held to the files as they are now (`outdated_index.lua`): one in a file that is gone is dropped, and a line that moved since the index was built is found again by its text or its name. An index that names files that are gone is told of once: it does not know newer files either.
- Tools this buffer lacks are not listed; `:CodeSearch` with one reports why and runs nothing. One search at a time: a notice after 1 s, a stop at 30 s.

### Keys and commands

| Command | Does |
|---|---|
| `:CodeSearch [tool [kind [pattern]]]` | Search with a tool this buffer supports (`<leader>i/`) |

### What it needs

`clangd`, `cscope`, `tags` files, GNU Global, `rg` or `fd`, each for its own tool; Telescope (installed with cscope_maps).

## Key cheat sheet

Every key in one searchable list (`key_cheat_sheet.lua`): this configuration's, the plugins' and Neovim's mappings in every mode (the current buffer's included), and Neovim's built-in commands as `$VIMRUNTIME/doc/index.txt` documents them. A mapping shows where it was made; a built-in that a mapping replaces is marked so. The file is read once per session, and nothing loads before `<leader>sK` or `:KeyCheatSheet`.

### Keys and commands

| Command | Does |
|---|---|
| `:KeyCheatSheet` | Every key, mapped and built-in (`<leader>sK`) |

### What it needs

Neovim's `doc/index.txt` for the built-in commands; without it only mappings are listed.

### Systems

Linux, macOS and Windows alike.
