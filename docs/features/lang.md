# Languages

C and the Linux kernel first: clangd, cscope and `tags` tuned for big trees, assembly that reads right, CUDA and Visual Studio projects in clangd; then Lisp, Racket, Ruby, Haskell, Lean, Python, Elixir, Rust, TypeScript, C#, Blood and Markdown. One spec file per language in `lua/plugins/lang/`, with its parsers, Mason packages, servers, formatters, linters and debugger; code: `lua/features/lang/`, `after/`, `queries/`.

## C and C++

- **Default style** (`styles/c_family/`, `c/coding_style.lua`). C, C++, CUDA, Objective-C and Objective-C++ follow the coding style of [c-programming](https://github.com/yugeun-song/c-programming) wherever a file is opened: `nvim test.c` in an empty directory needs no `.clang-format` and no `.editorconfig`. The style is two files of this repository, and nothing outside it is read:
  - `styles/c_family/.clang-format` holds the values of c-programming's `.clang-format`: LLVM-based, 4 spaces, function braces on their own line, braces on every body, includes grouped (main header, `<...>`, `"..."`), no column limit. It adds the main header of `.cu` files, and spells one value as clang-format before 22 reads it. clang-format 17 or later formats by it (`<leader>cf` or `:LazyFormat`).
  - `styles/c_family/.editorconfig` holds what the editor does: 4 spaces, `textwidth=100` and a final newline. It sets no encoding and no line ends: a file read keeps its own, a new one gets UTF-8 and LF. The text past column 100 is tinted (`TextOverflow`, `ColorColumn`'s colors unless a colorscheme sets it), from the first character that ends past it; a line within the limit shows nothing. Inline virtual text (inlay hints, off by default) counts toward the column.
- **A project's own files win**, each in its own domain: a `.clang-format` above the file replaces the whole style, an `.editorconfig` the properties that it sets. Its indentation counts only from a section for C files, such as `[*.{c,h}]`, and clang-format then formats with it: the two spaces that a repository of Markdown and JSON sets in `[*]` do not reach C. A compile database replaces the flags below, and `.clangd`'s `CompileFlags` apply after them.
- **Indentation** (`c/indentation.lua`) comes from the `.clang-format` in force: `IndentWidth`, `UseTab`, `TabWidth`, and for `'cinoptions'` `IndentCaseLabels`, `ContinuationIndentWidth`, `AccessModifierOffset` and `NamespaceIndentation`, or their `BasedOnStyle` defaults. The document is the one clang-format 23 uses for the file (`Language: C` for `.c`, else `Cpp`, else the one without `Language`; `Cpp` for the rest, `.cu` too). A file with no such document defers to the next one up; `BasedOnStyle: InheritParentConfig` builds on it. Lines are indented by Neovim's `cindent()`, not by tree-sitter, which puts `case` a step in from `switch` in every style. `list` is on; existing lines are formatted only on request.
- **clangd without project files.** clangd takes only a predefined style, so where it formats or writes code (code actions, fixes) without a `.clang-format` it uses WebKit, the nearest: on the sources of [c-programming](https://github.com/yugeun-song/c-programming) 10% of the lines differ from this style, against 77% with clangd's default LLVM. clangd checks a file without a compile command with `-Wall -Wextra -pedantic -Wshadow -Wformat -Werror=format-security -Wno-unused-parameter -Wno-language-extension-token`, but not `-std=gnu11`, the style's default standard: these flags reach C++ and headers too. The C99 and C11 constructs in such a header are not flagged as extensions.
- **clangd** (`lua/plugins/lang/c.lua`, `c/clangd.lua`): `--background-index --clang-tidy --completion-style=detailed --header-insertion=never --fallback-style=WebKit --pch-storage=disk --background-index-priority=background --limit-results=200 --limit-references=2000 --log=error -j=<all CPUs>`. It starts from PATH, Mason's `bin` first; Mason has no clangd for ARM64 or musl Linux. Its temporary files go to a private directory per Neovim under `stdpath("cache")`, removed when that Neovim exits.
- **cscope**: cscope_maps.nvim with Telescope under `<leader>i`, loaded by its commands and keys. A query reads only the nearest `cscope.out` above the current buffer, so one tree never answers for another. cscope reads assembler as C, so `find g` drops an assembler hit only when its line proves a use and its file spells nothing else that could define the word; every hit stays when all would go. A line of its output in another form (its messages, files that hold control characters) is skipped.
- **Files that change later** (`c/clangd_answers/`). clangd reads the files that are not open when it starts and does not look at them again, so it goes on naming lines and files as they were before another program edited, moved or deleted them. Every answer that names places (`gd`, `gr`, `gI`, `gy`, symbols, calls) is checked against the disk: clangd is given the files that changed, as they are now, and asked again, and what is gone is left out. For what was in a file that is gone, ripgrep finds the files that hold the name now, and clangd reads those too; where no definition is left, `gd` goes to the declaration. A file is read once for each change, and a key waits at most 2 s for it; with nothing changed it costs a look at each file's time. cscope's answers, GNU GLOBAL's and the tags are held to the files as well: a hit in a file that is gone is dropped, and a line that moved is found again ([code search](editor.md#code-search)). An index or a `compile_commands.json` that names files that are gone does not know the newer ones either: a notice says once which to build again.
- **One name in several programs** (`c/clangd_answers/same_name.lua`). clangd tells functions and variables that other files can use apart by their name alone, and static ones by the name of their file without its directory. In a project of several programs, the references to `main`, or to a static `helper()` of `a/main.c`, would be those of every program. So `gr` leaves out a source file that defines the name itself, when yours does too or when that definition is static. `gd` goes to a definition in your file's directory, else to the one whose file includes the header that declares the name in yours; where neither tells, it offers all of them, the nearest first. Which objects are linked together is in no file that clangd reads: uses in another program that defines the name in a file of its own stay in the list.
- **Which compile database** (`c/clangd_config.lua`, `c/compile_commands.lua`). Where this configuration reads one itself (`gf`, assembler, CUDA), it takes the one clangd takes: what `CompilationDatabase` names in the user's `clangd/config.yaml`, else in the nearest `.clangd`, for the paths that their `PathMatch` and `PathExclude` let through; else the `compile_commands.json` of the nearest directory above the file, or of its `build/`.
- **`<C-]>`** jumps through `tags` (`make tags`): the language server's `tagfunc` is cleared in C, C++, CUDA and assembler buffers. `'tags'` searches upward from the buffer and ignores the working directory.
- **`gf` on `#include`** (`c/include_gf.lua`): with a [compile database](#c-and-c) or a `compile_flags.txt` above the file (or in `asm` buffers through `clangd_asm`, for headers inside the project root), clangd's header; else a matching `tags` entry, `cscope.out` file or `cscope.files` line (a picker when several match); else the built-in `gf`.
- **All `#if` branches** (`c/all_ifdef_branches/`): `<leader>uB` colours every preprocessor branch and answers hover, definition and completion in the inactive ones through extra clangd instances (at most 8). Off by default; the choice is saved and every running Neovim follows it.

## Assembly

- **Filetypes**: `.S`, `.s`, `.sx` are `asm`; `*.lds` and `*.lds.S` are `ld`. Parsers: `asm`, `c`, `cpp`, `linkerscript`, `devicetree`.

- **`.S` and `.s`**: a line that starts with a preprocessor directive is parsed as C (`after/queries/asm/injections.scm`); a `#` comment after an instruction stays a comment. This is injection, not preprocessing: `#if 0` bodies stay highlighted.

- **Assembly colours** (`asm/syntax_highlighting.lua`) in `asm` buffers and, in C, C++ and CUDA, in the `asm("…")` templates and the `.macro` blocks that a header holds for assembler files, since tree-sitter-asm misparses labels, dotted mnemonics and GCC operands (`queries/asm/highlights.scm` keeps only its comments and strings). The templates are found in the text (`asm/inline_templates.lua`), because tree-sitter-c reads neither a macro that stands for `asm` (the kernel's `asm_inline`, `asm_goto_output`) nor one that takes strings (`ALTERNATIVE("nop", "lfence", …)`). CUDA's device templates are PTX: its registers (`%r1`, `%rd1`, `%%tid.x`), operand types (`.u32`, `.pred`), guards (`@p`) and `{ }` scopes read as such. A token it does not know stays plain.

- **Macro bodies** (`c/macro_body_highlighting.lua`): after `#x`, `a##b` or a macro used as an `asm` template, tree-sitter can drop a quote and swap strings and code. A `#define` body is re-parsed with those constructs masked, a function line gets lexer colours, and the assembly colours of `asm` templates lie above both.

- **`gd`, `gr` and `K`** (`asm/`) work in assembler files, and in C, C++ and CUDA while the cursor is in the template of a GNU C `asm` statement, which clangd only knows as a string, or in a `.macro` block. They are the language server's own keys: anywhere else they do in C what LazyVim gives them. x86-64, AArch64 and RISC-V read the same way.
  - **Inside the buffer**: a numeric label (`1b`, `2f`), the parameter of a `.macro` (`\reg`) or of a `#define`, and an operand of the `asm` statement (`%[name]`, `%0`, `%l[label]`) lead to what they stand for.

  - **Words that name no symbol**: a register, an instruction, a directive or an operand keyword is defined only by a `.macro`, `#define`, `.req` or `.set` of that name; without one Neovim says so and stays. The place decides, not the name alone: `f1` is a function in `call f1`, `s1` a label in x86 code, whose registers carry a `%`, and `init_el1` a system register only behind `mrs` and `msr`.

  - **`gd`** jumps to one hit and opens several in the `<leader>i` picker. It checks, in order:
    1. `clangd_asm`'s answer for a word's `#define` or on an `#include` line;
    2. the file's own lines, without those that `#if` leaves out (`asm/own_definitions.lua`): a label, an assignment, `.req`, `.macro`, in C also functions and variables. Of several assignments to one name the last one above holds; in a `.macro` any that may come before its call does;
    3. the file's macro calls that define the word (`asm/macro_calls.lua`). `clangd_asm` says what a call expands to: `SYM_FUNC_START(name)` makes a label, `EXPORT_SYMBOL(name)` does not. A `.macro` is followed through its body. Where clangd does not say, the first call that may define the word counts, by the macro's name, and an alias at either place (`weak_alias (name, alias)`). `_C_LABEL(name):` is the symbol itself, `L(name):` a label of its own;
    4. the files that the file includes (`asm/included_files.lua`): their `.macro`, `.set` and labels. Only a file that includes a `.macro` can use it, so `adr_l` in an arm64 file is never 32-bit arm's. Where a header defines one in several branches of `#if`, clangd (17 or later) says which is seen;
    5. the rest of the project (`asm/project_definitions.lua`): the tags, cscope, else GNU GLOBAL, and the files themselves through ripgrep when none of these knows the word, or the index does not know all the files (one it names is gone, or it lacks the one you are in). What a line means is read in its file, so every index leads to the same place: a function or a variable of C that is not `static`, a label that its file exports, a linker script's assignment, a call at file scope such as `DEFINE_PER_CPU(type, name)`. Sources that the compile database names come before others, definitions before declarations, near files before far ones;

    then the built-in `gd`.

  - **`gr`** lists the uses in that picker: for a numeric or `.L` label, a parameter, an operand, a register or a keyword those in the buffer, for a label or a variable that the file does not export those in the buffer and in the files that include it; else the buffer's, what `clangd_asm` sees of a `#define`, and cscope's, else GNU GLOBAL's, with ripgrep's where that index does not know the word or all the files. What only shares the name is left out (`asm/same_symbol.lua`): files that define the name themselves (a static function, another `main`, another `.macro`), sources that the compile database does not name and headers out of their reach, C where no declaration makes a label known, members, `#ifdef name` for a symbol, and comments, also those that an earlier line opened. On a word of a comment, `gr` lists what it lists on the same word in the code, and comments only when no code holds it. cscope and GNU GLOBAL index no strings: with one of them, uses in the inline assembly of other files show only in `<leader>i/` (ripgrep).

  - **`K`** shows a `#define` with its expansion through `clangd_asm`, anything else as the lines of its definition, and the man page of a name the project does not define.

  - **What helps most** is a compile database that lists the `.S` files, which clangd needs anyway: it says which headers, branches and sources belong to the program. Without one, clangd reads the file with guessed flags. What it finds in a branch of `#if` or in the system's headers may then be another definition than the build's, so the project's other ones are offered too, and a macro that several architectures define opens the picker.

  - **Limits**: a cscope or `global` query stops after 2 s and shows what else was found; so does ripgrep, which searches the language server's root, else the nearest project's, else only the file's own directory, with what git ignores and without hidden files. A name that only exists after the build (the kernel's `__pi_` symbols, a label pasted together from arguments) is in no file. A file that is built into two programs uses the names of both.

- **`clangd_asm`** (`asm/clangd_asm.lua`): a second clangd that reads `asm` buffers as C, for what the preprocessor does (`asm/preprocessor.lua`): where a name is `#define`d and used, what a macro's call expands to, which lines `#if` leaves out. It has no background index, no tidy, completion, tokens, formatting or diagnostics. It gets AT&T's `$SIZE` with a blank for the `$`, which C would count to the name. It works without any setup (`-x c -D__ASSEMBLER__`, the names that projects use for the same, such as `__ASSEMBLY__`, and the project's root and its `include/` as include directories). Where the project says how a `.S` file is compiled, that command is translated (`asm/c_mode_command.lua`): the file's entry in the [compile database](#c-and-c), else `compile_flags.txt`, else the entry of the nearest file in the database. Kept are include directories, definitions, forced includes and the machine's options, which decide macros such as `__riscv_vector` or `__AVX2__`; the target comes from `--target`, else from the compiler's name (`aarch64-linux-gnu-gcc`). clang refuses some of gcc's options (`-mabi=lp64` for AArch64) and some targets: the command is then given without the machine's options, then without the target, and what was refused is not tried again. MSVC's `/I`, `/D` and the like are translated too. A file that stays unreadable loses this server, and the keys go on without it.

## CUDA

clangd reads `.cu` and `.cuh` files in clang's CUDA mode on every system (`lua/plugins/lang/cuda.lua`, `cuda.lua`); nothing here runs for C or C++ files.

- **nvcc compile commands.** A database written for nvcc (CMake's, Bear's) holds options clang does not take. An open CUDA file whose command is nvcc's gets the clang command that compiles it the same way (include directories, definitions, standard, the first GPU of `-arch` or `-gencode`, the toolkit nvcc belongs to) through clangd's `compilationDatabaseChanges`. The database is not touched; a command that is already clang's is left alone.
- **nvcc-only spellings.** clang lexes only `<<<` and `>>>`; its errors on a launch written `k << <grid, block >> > (args)`, as Visual Studio's formatter writes it, are dropped, and so is "not used directly" for `cuda_runtime.h`, `cuda_runtime_api.h`, `cuda.h` and `device_launch_parameters.h`. Every other diagnostic stays.
- **No compile command.** clangd's fallback flags name the toolkit in `CUDA_PATH` or `CUDA_HOME`, else the one `nvcc` on PATH belongs to, else an installed toolkit under `/usr/local/cuda`, `/opt/cuda` or `%ProgramFiles%\NVIDIA GPU Computing Toolkit\CUDA\v*`.

## MSVC toolchain

Windows only (`c/msvc_toolchain/`).

- **Developer environment** (`developer_environment.lua`): vswhere finds the newest Visual Studio with the MSVC tools; its `VsDevCmd` runs once in the background, and what it changes is kept in `stdpath("state")/nvim-config/msvc_developer_environment.json`. Each start sets those variables (`INCLUDE`, `LIB`, `LIBPATH`, the VCTools and Windows SDK ones; none already set is replaced) and appends the directories to PATH: clangd reads `INCLUDE`, and `:terminal` and `:make` get `cl`, `link`, `nmake` and `msbuild`. A start from a Developer Prompt changes nothing; after a Visual Studio or Windows SDK update (the recorded toolset gone, or a version installed or removed beside the ones it chose) it is captured again; `<leader>uX` turns it off and on.
- **Compile databases** (`compile_database.lua`, `msbuild_queries.lua`, `clangd_command.lua`): `compile_commands.json` beside the nearest `.sln` or `.slnx` (else `.vcxproj`), from MSBuild itself. MSBuild reads the projects in a design-time build, as IntelliSense does: nothing is compiled or built, nothing is written beside a project or into its `$(IntDir)` and `$(OutDir)`, and no file of the project or of Visual Studio is changed.
  - **Which solution or project.** The search goes up from the file to the repository's root (the nearest directory with `.git`) and no further. Outside a repository, a solution further up than the nearest `.vcxproj` is used only when it lists that project, so a solution in a parent folder others can write cannot take a project over.
  - **Read as the solution builds it.** MSBuild reads the solution: its configurations, each project's own configuration and platform under them (a solution's `x86` is usually its projects' `Win32`), and what a solution build passes to every project (`$(SolutionDir)` and the rest). Its design-time targets then give, per project, the cl switches of every source (`GetClCommandLines`, as IntelliSense reads them) and the directories a build puts in `INCLUDE`. A unity build is listed by its own sources, not by unity files; the standard library's module units (`std.ixx`), which MSBuild adds to every C++20 project, are left out.
  - **Written for clangd.** An entry names the project's compiler, the clang target Microsoft's targets give its platform, its system include directories (`/imsvc`) and cl's switches, so a file is read with the project's toolset and Windows SDK whatever environment Neovim has. `/external:W1` to `W4` is left out: clang-cl reads it as `-Wsystem-headers`. CUDA projects' `.cu` files come from the same run, with the toolkit, GPU, defines and include directories NVIDIA's build customization resolves.
  - **Which configuration.** `:MsvcCompileDb [Configuration] [Platform]` takes the solution's own names, completed from its last database. Unasked: the last one used, else the machine's platform when the solution has it, else what MSBuild builds by default.
  - **Kept current.** MSBuild runs what a project defines, so a project's first database is made only by `:MsvcCompileDb`; opening a file of a project without one says so. From then on, opening a C, C++ or CUDA file rebuilds it in the background when it is behind: an input changed (the solution, each `.vcxproj`, the `.props` and `.targets` they import, `Directory.Build.*`), a Visual Studio or Windows SDK update moved the toolchain its entries name, or this configuration writes it differently now. Writing one of those inputs in Neovim checks again. A database that would say the same is left as it is: clangd is not restarted, and a check Neovim made by itself says nothing. Only the file it wrote is rebuilt unasked; its record keeps that file's size, time and SHA-256. A `compile_commands.json` it did not write is left alone, and so is one changed since: when a rebuild is due, it says so once and stops rebuilding it. `:MsvcCompileDb` replaces any database and says so when it replaces one it did not write. `vim.g.msvc_compiledb_auto = false` keeps it to `:MsvcCompileDb`.
  - **What stops it is said**, with MSBuild's own errors: no MSBuild, a configuration the solution has not (and the ones it has), a project MSBuild cannot load (the others keep their entries), a platform toolset or Windows SDK version that is not installed, a clangd older than the toolset's C++ library accepts. MSBuild's output of the last run is kept in `stdpath("state")/nvim-config/msvc_compile_database.log`.
- **This repository's native programs** (`c/clangd.lua`, `lua/features/util/windows/native_build.lua`): a clangd whose root is this repository, or `native/` in it, gets the `cl` commands that build `native/*.c` and their tests (`tests/<program>/*.c`, with the switches `run.ps1` compiles them with) through `compilationDatabaseChanges` when it starts. Those files are read as their build compiles them, from the first parse, and the background index covers all of them: references and workspace symbols reach the tests that are not open. A `compile_commands.json` would need this machine's absolute paths in the repository; clangd keeps this index in its own cache directory (`%LOCALAPPDATA%\clangd\index`), as for any file without a database.
- **MinGW**: with `vim.g.clangd_query_driver = true`, clangd gets `--query-driver` for the exact `gcc`, `g++`, `cc`, `c++`, `clang` and `clang++` executables on PATH, so a database written for MinGW's gcc gets gcc's target and system includes. Off by default: clangd runs the allowed driver a database names with that database's own `-specs`, `--sysroot` and `-target`, and a `-specs` file can make gcc run any program, so turn it on for trusted projects only. A directory is never allowed: its neighbours (cmake's `cpack`, a `.bat`) and, on Windows, a path leaving it through `..` would pass too.

## Common Lisp

- The `commonlisp` parser highlights `lisp` buffers. [alive-lsp](https://github.com/nobody-famous/alive-lsp) runs in SBCL as the language server, enabled when `sbcl` is on PATH and its directory holds `ocicl.csv`. `ocicl lint` adds INFO diagnostics on read and write when `ocicl` is on PATH. `'` and `` ` `` are not auto-paired and nothing is formatted on save. `.el` files get neither server, linter nor REPL keys.

- `scripts/alive_lsp_over_stdio.lisp` runs alive-lsp over stdio instead of a TCP port, turns `*read-eval*` off, and reshapes the hover, definition, formatting and shutdown replies. It calls alive's internal `create-deps`: re-check it before moving the pin.

- Install alive-lsp into `stdpath("data")/nvim-config/alive_lsp` (`~/.local/share/nvim/nvim-config/alive_lsp` on Linux), pinned to the v0.4.5 commit:

  ```sh
  mkdir -p ~/.local/share/nvim/nvim-config/alive_lsp && cd ~/.local/share/nvim/nvim-config/alive_lsp && : > ocicl.csv
  OCICL_LOCAL_ONLY=1 ocicl install git+https://github.com/nobody-famous/alive-lsp@85f118b85d1543bb7413166b6793b87975b4d439
  ```

- **REPL** (`lisp/repl.lua`): `sbcl` in a bottom terminal split, started in the project root (`ocicl.csv`, `.git` or an `.asd`). Code reaches it through a temporary file that `(nvim-repl:ev …)` reads and deletes, never through the pty; no socket is opened, and ocicl's `*download*` is off.

## Racket

`racket` alone: the `racket` parser highlights, Neovim's runtime indents, and its racket ftplugin makes `K` run `raco docs`. No language server. The REPL is `racket -i` in a bottom terminal split, in the nearest folder with `info.rkt` or `.git`; under `TERM=dumb` xrepl reads plain lines and saves no history, and forms go through temporary files the REPL deletes after `,ld`.

## Ruby

- **Server**: ruby-lsp (Mason) for symbols, hover, go-to-definition and completion, with `BUNDLE_GEMFILE` set so it never writes `.ruby-lsp/` into the project nor installs or updates gems from the network: it runs on Mason's pinned gems. It needs Bundler on PATH and starts only when both are there. The root is the folder with `Gemfile` or `.git`, else the file's folder, never `~` or `/` (ruby-lsp indexes the root and loads every `ruby_lsp/**/addon.rb` in it).
- **Lint and format**: `rubocop --lsp` (Mason) over stdio; ruby-lsp's own formatter and linters are off. Without a `.rubocop.yml`, RuboCop's defaults apply.
- **Indent**: two spaces, from Neovim's ruby ftplugin (`ruby_recommended_style`), as the Ruby style guide and RuboCop ask.
- **Debugging**: rdbg (Mason) over a Unix socket in Neovim's private temp folder, never TCP ([debugging](dap.md#adapters)); not on Windows, where Neovim reaches only named pipes and rdbg's TCP has no authentication; without rdbg, Ruby has no debug configuration.
- **REPL**: `irb` in a bottom terminal split (its keys exist only where `irb` does), in the nearest folder with `Gemfile` or `.git`. Code goes through a temporary file that irb evaluates in its own binding and deletes, under the buffer's path and line, so locals stay visible and `require_relative` and backtraces point at the buffer. irb also runs a `.irbrc` in that folder, as it does in a terminal.

## Haskell

[haskell-tools.nvim](https://github.com/mrcjkb/haskell-tools.nvim) (`^11`) runs haskell-language-server for Haskell and Cabal files (lspconfig's `hls` is off), with the `haskell` parser and `hlint` when it is on PATH. GHCup's `bin` (`haskell.lua`: under `GHCUP_INSTALL_BASE_PREFIX`, which GHCup's installer sets, else `~/.ghcup/bin` on Linux and macOS) is appended to PATH when Haskell is first needed, so an earlier program of the same name wins.

## Lean, Python, Elixir, Rust, TypeScript

- **Lean 4**: lean.nvim opens the infoview at the bottom. If Lean or Lake is missing from PATH, Neovim checks `$ELAN_HOME/bin` or `~/.elan/bin` before it starts the server. `lake serve` uses the toolchain the project pins. In a Lake project with `lean-fmt.toml`, `:LazyFormat` and `<leader>cf` use its `lean-fmt` for the current buffer. Format on save starts disabled for Lean.
- **Python**: `ty` (Mason) for types and hover; `ruff`, when on PATH, lints (hover off) and formats through conform; debugpy through nvim-dap-python.
- **Elixir**: `expert` is the only server; `elixir-ls` stays for debugging. Each session gives Expert a random cookie instead of the public `expert` one and keeps its manager on loopback.
- **Rust**: rustaceanvim runs its own rust-analyzer (lspconfig's is off); a file outside a cargo project gets `RUSTC_BOOTSTRAP=1` and no cargo autoreload.
- **JavaScript and TypeScript**: `vtsls` and `oxlint`; js-debug for nvim-dap, under the names a VS Code `launch.json` uses too.

Their debuggers: [debugging](dap.md#programs).

## C\#

Microsoft's Roslyn language server (`csharp.lua`), the one Visual Studio Code's C# extension runs, with the `c_sharp` parser. The .NET SDK runs it with `dotnet tool exec`: the pinned `roslyn-language-server` package comes from nuget.org into the NuGet cache, so nothing is installed globally and PATH is left as it is. It starts from Neovim's cache directory, so the opened repository's `NuGet.config` and `global.json` cannot choose the package's source or the SDK that runs it. nvim-lspconfig's check of the server's version is off: it runs the same command in Neovim's working directory, where the repository's `global.json` applies, and waits about a second for it at each start. It opens the nearest `.sln`, `.slnx` or `.csproj` above the file.

- Formatting and code style come from the project's `.editorconfig`, as in Visual Studio and `dotnet format`.
- Telemetry is off. The server gets `--telemetryLevel off`. The .NET CLI gets `DOTNET_CLI_TELEMETRY_OPTOUT`, because Microsoft's builds of the SDK send telemetry for `dotnet tool exec` and for the server's restores. Each Neovim starts its own server, which ends with Neovim.
- Loading a project runs its MSBuild files, as any C# IDE does. Restore and design-time builds write the project's `obj` output, so a tree that Visual Studio on Windows and Neovim in WSL both open needs an output directory per system (`ArtifactsPath` or `BaseIntermediateOutputPath` set per OS in `Directory.Build.props`), or each side's restore replaces the other's.
- No debugger: Microsoft's .NET debugger is licensed for Microsoft's IDEs only, and no third-party one is set up.

## Blood

[Blood](https://blood-lang.org)'s own toolchain (`blood.lua`): `blood lsp` is the server, with diagnostics, hover, go-to-definition, symbols and folding. It has no completion, rename, references or formatting yet.

- **PATH** (`blood/toolchain.lua`). The installer leaves PATH to the shell's startup file. Where `blood` is missing from it (Neovide started from the desktop, a shell without that line), Neovim appends `$BLOOD_HOME/bin`, else `~/.blood/bin`, so an earlier `blood` wins.
- **Parser and queries** come from the sources of the installed release, which `~/.blood/default` names, so no version is written here. The first start downloads that release's source archive (59 MB for v0.0.30) and keeps only the built parser and the queries. After `blood update`, run `:TSUpdate blood`. Without a toolchain the parser is not asked for; on Windows, where the installer uses another directory, there is none.
- **Style.** Blood has no formatter. `after/ftplugin/blood.lua` and `blood/indentation.lua` are its own Neovim files: four spaces, `//` comments, and its indentation while typing and on `=`, which needs no parser.

## Markdown

markview.nvim renders Markdown in place (`markdown.lua`); it loads at startup, as its README asks. `rumdl` lints without a line-length limit, unless the project's rumdl or markdownlint config sets one.

## Tree-sitter parsers

Each language file adds its own parsers; `lua/plugins/treesitter.lua` adds those of the languages without one (`awk`, `css`, `dockerfile`, `erlang`, `git_config`, `git_rebase`, `gitattributes`, `gitcommit`, `java`, `julia`, `kconfig`, `kotlin`, `make`) to LazyVim's list.

## Keys and commands

| Command | Does |
|---|---|
| `:MsvcCompileDb [Configuration] [Platform]` | Windows: rebuild `compile_commands.json` from the nearest `.sln`, `.slnx` or `.vcxproj` now, and keep that configuration for the automatic rebuilds (the solution's own names; unasked, the machine's platform when the solution has it) |
| `:Cscope`, `:Cs` | cscope_maps' commands; the `<leader>i` keys run `:Cscope find …` |
| `:Cstag NAME` | cscope's definitions of a name, else its tags |

Keys: [C and kernel navigation](../keymaps.md#c-and-kernel-navigation), [Haskell, Common Lisp, Racket, Ruby](../keymaps.md#languages).

For a kernel tree, generate the indexes first: [installation](../installation.md#requirements).

## What it needs

| Part | Programs |
|---|---|
| C and C++ | `clangd`, `cscope`, `ctags` |
| CUDA | the CUDA toolkit |
| Assembly | the `asm` parser; `clangd`, and `cscope`, `ctags`, GNU Global or `rg` for `gd`, `gr` and `K` |
| MSVC toolchain | Visual Studio 2026 or its Build Tools, with the C++ tools (MSBuild is found through vswhere); a `clangd` as new as that toolset's C++ library asks for |
| Common Lisp | `sbcl`, `ocicl`, alive-lsp |
| Racket | `racket` |
| Ruby | `ruby`, Bundler, `irb`; ruby-lsp, rubocop and rdbg from Mason |
| Haskell | `ghc`, `cabal`, `haskell-language-server`, `hlint` |
| Lean | `elan` |
| Python | `ruff` |
| C# | the .NET SDK 10 or later (`dotnet tool exec`) |
| Blood | `blood` |
| Parsers | the `tree-sitter` CLI, a C compiler, `curl`, `tar` |

## Systems

Everything runs on Linux, macOS and Windows, except the MSVC toolchain (Windows only) and Blood's parser (Linux and macOS). cscope has no native Windows build: register one by path ([installation](../installation.md#windows)).
