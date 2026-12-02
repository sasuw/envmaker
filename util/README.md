# Shell rewrite utilities

Optional line-based, heuristic helper scripts in `util/` rewrite shell
function definitions and static aliases in a dotfiles repository without
running a shell syntax check. All example commands below run from the
repository root.

Recommended workflow for both helpers:

1. Preview with `-n` or `--dry-run` and inspect the listed target paths.
2. Apply the rewrite to the intended source checkout or explicit files.
3. Review the diff against the numbered `.orig` backups (or `git diff`).
4. Check the rewritten files with the target shell (`zsh -n`, `bash -n`, or
   `dash -n`).

## Removing `function` keywords from shell scripts

`util/remove_function_keyword.sh` is a line-based rewriter that removes a
leading `function` keyword from matching lines (for example turning
`function name { ... }` or `function name() { ... }` into `name() { ... }`).

```bash
# Process the configured dotfiles repository (single-repository mode)
./util/remove_function_keyword.sh

# Preview matching files while leaving targets untouched
./util/remove_function_keyword.sh -n

# Process one configured source in stack mode
./util/remove_function_keyword.sh --source personal -n

# Process specific files or directories
./util/remove_function_keyword.sh path/to/script.zsh
./util/remove_function_keyword.sh ~/dotfiles/parts/shell
```

### Target selection and options

- Stack mode requires `--source ID` or explicit positional paths (not both),
  and `--source` cannot be combined with `--dotfiles-dir`. The same rules apply
  to `util/convert_aliases_to_functions.sh`; neither utility silently chooses a
  source. In stack mode, managed `$HOME` links and control paths are refused as
  write destinations; point to the intended source checkout instead.
- In single-repository mode with no target specified, the script reads
  `dotfiles_dir` from `${XDG_CONFIG_HOME:-$HOME/.config}/envmaker/config`
  (or `--dotfiles-dir PATH`) and recursively scans regular non-binary files in
  that tree, skipping `.git`, `*.orig`, `*.orig.*`, `*.bak`, `*.swp`, and `*~`.
  Because directory scans do not filter by shell extension, other text files
  such as Markdown documentation are scanned too.
- Positional arguments override the default and can be individual files or
  directory trees.
- Pass `-n` or `--dry-run` to list each matching file path and its proposed
  `.orig` backup path while leaving target files untouched, so you can inspect
  every target before applying.

### Backups and limitations

- Matching runs line by line with `sed` and does not parse shell syntax. Any
  matching line inside a heredoc, a multiline string literal, or a non-shell
  text file (such as a fenced example in Markdown) can be rewritten.
- On apply, rewritten content is written to a temporary file in the target's
  directory, original file permissions are preserved, a numbered `.orig` backup
  (`.orig`, `.orig.1`, `.orig.2`, and so on) is copied before replacement, and
  the file is replaced only when its content changed. No shell syntax check
  runs before or after replacement.

## Converting aliases to functions

`util/convert_aliases_to_functions.sh` is a line-based, heuristic rewriter that
converts common single-line `alias` assignments into argument-forwarding
functions. Quoting, spacing, reserved words, and file location can change the
result, so always preview first and verify the rewritten files with your shell.

```bash
# Process shell source files in the configured dotfiles repository (single-repository mode)
./util/convert_aliases_to_functions.sh

# Preview matching files while leaving targets untouched
./util/convert_aliases_to_functions.sh --dry-run

# Process one configured source in stack mode
./util/convert_aliases_to_functions.sh --source personal --dry-run

# Process a specific file or directory
./util/convert_aliases_to_functions.sh path/to/aliases.zsh
```

### Target selection and options

`util/convert_aliases_to_functions.sh` uses the same target-selection options
as `util/remove_function_keyword.sh`:

- Stack mode requires `--source ID` or explicit positional source paths (not
  both), and `--source` cannot be combined with `--dotfiles-dir`; managed
  `$HOME` links and control paths are refused.
- In single-repository mode with no target specified, the script reads
  `dotfiles_dir` from `${XDG_CONFIG_HOME:-$HOME/.config}/envmaker/config`
  (or `--dotfiles-dir PATH`).
- Directory scans check regular non-binary files that match the script's
  shell-file filter (`*.sh`, `*.bash`, `*.zsh`, shell startup files `.bashrc`,
  `.bash_profile`, `.bash_login`, `.profile`, `.zshrc`, `.zprofile`, `.zshenv`,
  `.zlogin`, `.zlogout`, or a `sh`, `bash`, or `zsh` shebang), skipping `.git`,
  `*.orig`, `*.orig.*`, `*.bak`, `*.swp`, and `*~`. Passing a file path
  directly processes that file without the shell-file filter.
- Pass `-n` or `--dry-run` to list each affected file path and its proposed
  `.orig` backup path while leaving target files untouched, so you can inspect
  the targets before applying.

### Typical output and syntax selection

For a typical assignment such as `alias ll='ls -la'`, the converter emits
`function ll() { ls -la "$@"; }` when its Zsh heuristics match, and falls back
to portable `ll() { ls -la "$@"; }` otherwise. The Zsh heuristics match when
the file path contains `/.shellinclude/` or `/.localenv-interactive-*/` — both
path overrides take precedence over the filename and shebang — or when the
basename is `*.zsh`, `.zshrc`, `.zprofile`, `.zshenv`, `.zlogin`, or
`.zlogout`, or the first line is a `#!` shebang containing `zsh`. For example,
`.shellinclude/script.sh` (even with `#!/bin/sh`) and
`.localenv-interactive-test/.profile` receive the `function` keyword, while
`ordinary/.profile` falls back to `name() { ...; }`.

For simple bodies whose first token equals the alias name (for example
`alias ls='ls --color=auto'`), the converter prepends `command` to avoid direct
recursion. For a single-line anonymous-function body (`() { ... }`), it unwraps
the braces without appending `"$@"`.

On apply, original file permissions are preserved, updates go through a
temporary file in the target's directory without running a shell syntax check,
and each changed file gets a numbered `.orig` backup (`.orig`, `.orig.1`,
`.orig.2`, and so on).

### Limitations

- **Line-based rewriting can change literal text.** Matching runs line by line
  without parsing shell syntax, so a matching `alias ...` line inside a heredoc
  or multiline string literal within a processed file can be rewritten.
- **Sourcing check inspects only the first token.** The converter emits a
  warning and skips an alias when its body's first token is `source` or `.`
  (for example `alias setup='. ./settings.sh'`), because a function cannot
  preserve top-level shell scope. A compound body that runs another command
  before sourcing (for example `alias setup='printf start; . ./settings.sh'`)
  is still converted, running the sourced file in function scope and forwarding
  `"$@"`. Review any compound alias bodies that source files.
- **Quoting and spacing can change how multi-command lines are handled.** The
  line scanner splits at the first unquoted space or tab and inspects the
  remainder with simple patterns, so it does not reliably detect every form of
  trailing shell code or multiple commands on one line. Depending on quoting
  and spacing, a line may warn and stay unchanged (for example
  `alias a=ls b=pwd`, `alias a='ls'; alias b='pwd'`, or
  `alias a=ls;alias b=pwd`) or be rewritten without a diagnostic into a single
  function that absorbs the trailing command (for example
  `alias a=ls; alias b=pwd` or `alias a='ls';pwd`). Treat lines with multiple
  commands or trailing shell code as unsafe input and review them manually.
- **Name and syntax screening is character-based, not a shell parser.** The
  converter warns and skips some lines it recognizes by simple character or
  prefix checks — such as alias options starting with `-`, quoted names, empty
  values, unterminated quotes, or names outside its allowed character set
  (`[A-Za-z_][A-Za-z0-9_]*` in portable mode, such as `alias 1='ls'`, or
  `[A-Za-z0-9_.,:+?@%-]+` in Zsh mode). It does not reject shell reserved words
  or check syntax: for example, `alias if='ls'` passes the portable character
  check and is rewritten to `if() { ls "$@"; }`, which fails `dash -n`. Do not
  rely on warnings to catch every unsupported or invalid form; check every
  rewritten file with the target shell (`zsh -n`, `bash -n`, or `dash -n`).
