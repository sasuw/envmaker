# envmaker

envmaker links your dotfiles into `$HOME` with GNU Stow. You keep your
configuration files in a Git repository; envmaker picks the packages that fit
the current machine and links them into place. You can use one repository, or
stack a shared "generic" repository under a "personal" one so that your own
files override the shared ones.

An example dotfiles repository in envmaker's layout is
[sasuw/dotfiles](https://github.com/sasuw/dotfiles).

## How it works

```mermaid
flowchart LR
    subgraph repos["Your dotfiles repositories"]
        generic["generic<br/>(lower priority)"]
        personal["personal<br/>(higher priority)"]
    end
    discovery["Select packages<br/>common/ + matching parts/"]
    planner["Pick one winner<br/>per file in $HOME"]
    stow["GNU Stow"]
    home[/"$HOME<br/>symlinks"/]
    state[("Ownership records<br/>~/.local/state/envmaker")]

    generic --> discovery
    personal --> discovery
    discovery -->|one repository| stow
    discovery -->|stack of repositories| planner
    planner --> stow
    planner -.->|records links| state
    stow --> home
```

1. **Select.** In each repository, everything under `common/` is used. Packages
   under `parts/` are used only when they match this machine: its host name,
   its operating system, an installed command, or a rule script you write.
2. **Resolve.** With several repositories, envmaker decides which repository
   provides each file. The highest-priority repository wins the whole file.
3. **Link.** GNU Stow creates the symlinks in `$HOME`. In stack mode envmaker
   records which links it owns, so it can later remove or move exactly those.

## Install

envmaker is a set of Bash and Perl scripts; there is nothing to build.

```bash
git clone https://github.com/sasuw/envmaker.git "$HOME/envmaker"
```

You also need:

- Bash, Git and standard Unix tools such as `find`, `awk`, `sed`, `xargs`,
  `readlink` and `mktemp`. Hostname and OS discovery use `sort -z`.
- Git 2.34.1 or newer when a source is a Git worktree.
- Perl 5.16 or newer with its core modules, including `JSON::PP` and
  `Unicode::Normalize`. Some distributions package core modules separately.
- GNU Stow 2.4.1 installed at `/opt/stow-2.4.1/bin/stow`, with its Perl modules.

envmaker does not install any of these. [Prerequisites](docs/prerequisites.md)
shows how to build and install Stow under `/opt`, which needs administrator
rights. envmaker is tested on Linux; macOS and FreeBSD have not been verified.

The examples below call `envmaker.sh` through a shell variable:

```bash
envmaker="$HOME/envmaker/envmaker.sh"
```

## Use one dotfiles repository

Create a new dotfiles repository, or use an existing one you trust:

```bash
bash "$envmaker" init "$HOME/dotfiles"
```

`init` creates `common/`, `parts/`, `rules/`, a README, and a getting-started
guide. An existing destination may contain only valid `.git` metadata. The
command leaves home links and configuration untouched. A populated repository
might look like this:

```text
dotfiles/
├── common/                      # always used
│   └── git/                     # a Stow package
│       └── .gitconfig           #   -> ~/.gitconfig
├── parts/                       # used only when they match this machine
│   ├── hostname/laptop/         # only on the host named "laptop"
│   ├── ostype/macos/            # only on macOS
│   ├── application/tmux/        # only if the tmux command is installed
│   └── work/                    # only if rules/work exits with 0
└── rules/
    └── work                     # executable rule script for parts/work
```

Each directory directly below `common/` is a Stow package. Its contents mirror
paths relative to `$HOME`, so `common/git/.gitconfig` becomes `~/.gitconfig`.
A selected part works the same way: each directory directly below it, such as
`parts/hostname/laptop/ssh/`, is a package.

This is how envmaker decides which parts to use:

```mermaid
flowchart TD
    part(["Each directory in parts/"]) --> hasrule{"Is there a<br/>rules/NAME file?"}
    hasrule -->|yes| run["Run the rule"]
    run --> exit0{"Exit status 0?"}
    exit0 -->|yes| used["Part is used"]
    exit0 -->|no| skipped["Part is skipped"]
    hasrule -->|no| builtin{"Which name?"}
    builtin -->|hostname| host["Use parts/hostname/HOST<br/>HOST = output of hostname"]
    builtin -->|ostype| os["Use parts/ostype/OS<br/>linux, macos, bsd, ..."]
    builtin -->|application| app["Use each parts/application/CMD<br/>whose command CMD is installed"]
    builtin -->|anything else| inactive["Part is ignored<br/>(never executed)"]
```

A rule file that is not executable skips its part. Parts named
`hostname`, `ostype` and `application` never execute a part name: only
the `hostname` command runs, and installed commands are only looked up.
The generated `docs/getting_started.md` in your new repository explains the
layout again.

Preview, then apply:

```bash
bash "$envmaker" --dotfiles-dir "$HOME/dotfiles" listdirs
bash "$envmaker" --dotfiles-dir "$HOME/dotfiles" --yes --dry-run execstow stow
bash "$envmaker" --dotfiles-dir "$HOME/dotfiles" --yes execstow stow
```

After you add or remove files, run `execstow restow` the same way.

envmaker always runs Stow with `--no-folding`: directories in `$HOME` stay real
directories, and each file gets its own link. This lets several packages put
files into the same directory, such as `~/.config`.
If an earlier run folded a directory into another package of the same
repository as one directory symlink, envmaker replaces that link with a real
directory of per-file links before Stow runs. The new directory gets the
mode Stow itself uses (0777 minus your umask), and paths that Stow ignores are
skipped. If it cannot inspect or
replace such a link, it stops before Stow runs.

A preview only reports the links it would replace. A folded directory that is
empty becomes an empty real directory.

What envmaker does after a failure that follows the removal of a folded link
depends on where it happens. A stop does not undo earlier steps of the same
run. If envmaker detects that another process changed the new directory or
one of its new links, or if it cannot return to the parent directory
afterwards, it stops without trying to clean up or restore that path. If the
new directory cannot be created, opened or entered, it removes nothing and
only tries to recreate the original link; any entry still at that name makes
this fail. If a new link cannot be created or the directory mode cannot be
set, it tries to remove the links it made and the then empty directory, and
tries to recreate the original link only if that worked. Part of the new
directory can stay. If envmaker removed the original link and stopped before
finishing its replacement or restoring it, the error prints an `ln -s`
command with its exact text and path; run it once that path is free.

The lock keeps other envmaker runs out, but every removal acts on a name,
even right after a check of the entry there. A program that ignores the lock
can lose its own entry this way. A new link is checked only for its text, so
a link with the same text passes the check, and any file or link put there
after the check is removed. When the rollback removes the new directory, it
removes any empty directory at that path. Right before envmaker removes the
folded link, it checks it again; a file or link put there after that check
is removed instead, and a directory put there makes the removal fail and
stops preparation. A backup rechecks the source inode before removing the
conflicting name. A replacement put there after that check can still be removed.

Stack migration rechecks the inspected link before unlinking it. Recovery
journals identify legacy links by their recorded text and identify
folded-directory cleanup candidates by the saved plan. A same-text replacement
link or an empty replacement directory can be mistaken for an entry from the
migration. See the [pathname removal ledger](docs/removal_ledger.md).

To avoid typing `--dotfiles-dir` each time, create
`${XDG_CONFIG_HOME:-$HOME/.config}/envmaker/config` with:

```text
dotfiles_dir="~/dotfiles"
```

`--dotfiles-dir` still selects a legacy root for a single run. When a stack
owns the home target, the guard refuses legacy writes, including `execstow`
and `del`.

If a regular file is in the way of a link, envmaker creates a hard link to it
at `FILE.orig` or the next free numbered name (`FILE.orig.1`, `FILE.orig.2`,
and so on). It checks both names against the original inode before removing
the conflicting name. If the hard link cannot be made, including when another
program takes the planned backup name, envmaker keeps the source and any
existing backup and stops before Stow runs for that part. Move the conflict
aside and retry. A dry-run reports planned backup names without testing
whether the filesystem can create the links.

Check those backups before deleting them. A symlink in the way is left in
place, along with anything below it. Stow then reports a conflict.

To remove the links again, preview with `--yes --dry-run execstow delete`, then
run `--yes execstow delete`. It unlinks only the packages that are selected
right now. Links from a part that is no longer selected, for example because
its rule now fails or its command was uninstalled, stay in place. So keep the
repository and its original selection (rules, host name, installed commands)
until `execstow delete` has removed all its links.

`ls` lists every link into the repository below `$HOME`, at any depth, and
`--yes del` removes them, whether or not their part is still selected. Preview
the removal with `--yes --dry-run del`. A link counts when its own link text
points to the configured repository directory or into it, even if the file,
its folder or the whole repository no longer exists, also when the configured
path is a symlink whose target has moved. Links into an earlier repository
location do not count. Both commands look through all of `$HOME` on the same
file system, without following directory symlinks and without entering mount
points, bind mounts included, also when a mount appears while they run.

envmaker reads the configured path once, the way the system follows it, and
uses that one folder for `listdirs`, `execstow`, `ls` and `del`. A relative
path starts at the current folder, `CDPATH` plays no role, and `..` after a
symlink means the folder above the symlink's target. If that folder cannot be
entered, `listdirs` and `execstow` stop with an error, and `ls` and `del` still
find links that point to the configured path. The path is used byte for byte,
so a folder whose name ends in a newline is not mixed up with a neighbour
without it.

`ls` and `del` (also `--yes --dry-run del`) need the plain path of the
repository. If the configured path contains a `.` or `..` part, for example
`~/redirect/../dotfiles` or `./dotfiles`, both commands stop with an error
before they look through `$HOME`, and nothing is removed. The message names the
plain path to configure instead. `listdirs` and `execstow` still accept such a
path. A plain path that is a symlink, or that lies below a symlinked `$HOME`,
works as before.

A link's own text is read as written. A relative text that starts with `..`,
such as `../../dotfiles/common/app/file`, is the normal form that Stow writes
and works as before. Any other `..` is not resolved: a `..` after a folder
name, such as `~/redirect/../share/file` or `../redirect/../share/file`, and
every `..` in an absolute text, such as `/../srv/dotfiles/file`. Where
such a text leads can depend on symlinks along the way, and `ls` and `del` do
not follow it. If any link below `$HOME`
has such a text, `ls`, `--yes --dry-run del` and `del` print each of these
links under `could not be classified` and stop with exit status 5. Nothing is
listed and nothing is removed. `del` never removes such a link. Check each
one yourself, remove it or create it again with a text without that `..`, and
run the command again.

`ls` and `del` skip the repository itself and envmaker's
state folder `~/.local/state/envmaker` (or
`$XDG_STATE_HOME/envmaker`). They never list the configured repository
path, the state folder path, or envmaker's lock and ownership files
`~/.envmaker-lock` and `~/.envmaker-owner.json`, nor any symlink on
the way to them, following those paths the way the system does. If a folder
cannot be read, an entry cannot be inspected (also on one of those configured
paths), or a folder changes while it is being looked through, both commands
stop with an error and `del` removes nothing. `del` also refuses a configured directory that
is `$HOME`, contains it, or is `/`, and a configured path that stops naming
the folder envmaker read at the start of the run.

Right before each removal, `del` checks again that the folders on the way and
the link itself are unchanged. If something changed since the list was shown,
or a removal fails, it stops with an error and lists the links it already
removed. The lock keeps other envmaker runs out, but another program can still
replace a link in the moment between that last check and the removal.

The commands `plan`, `explain` and `migrate` work only in stack mode.

## Stack a generic and a personal repository

Put the repositories in the same config file instead of `dotfiles_dir`, lowest
priority first:

```text
source.generic="~/dotfiles/generic"
source.personal="~/dotfiles/personal"
```

Use either `source.*` entries or `dotfiles_dir`, not both.

```mermaid
flowchart LR
    subgraph generic["source.generic (lower)"]
        g_git[".gitconfig"]
        g_bash[".bashrc"]
    end
    subgraph personal["source.personal (higher)"]
        p_git[".gitconfig"]
    end
    subgraph home["$HOME"]
        h_git["~/.gitconfig"]
        h_bash["~/.bashrc"]
    end
    h_git -->|links to| p_git
    h_bash -->|links to| g_bash
    g_git -.-|hidden| p_git
```

The higher repository wins each file as a whole, by its path in `$HOME`. It
does not matter which package the file is in, or whether both copies are
identical. Delete the personal copy and the next apply links the generic one
again. Each repository keeps its own rules and hooks.

For a home directory that has no envmaker links yet:

```bash
bash "$envmaker" plan                         # which repository wins each file
bash "$envmaker" --dry-run execstow restow     # preview
bash "$envmaker" execstow restow               # apply
bash "$envmaker" explain .gitconfig           # winner and shadowed owners for this file
bash "$envmaker" ls                           # recorded links and their owners
bash "$envmaker" listdirs                      # selected directories as ID:PATH
```

A repeated `--source ID=PATH` option replaces the configured list for one run.
For scripts, pass `--json` before the command, for example
`bash "$envmaker" --json plan`. Successful operations write one JSON result
to stdout. Prompts and diagnostics go to stderr in JSON mode.

Stack mode is stricter than single-repository mode. It refuses to touch files
it does not manage, links that point elsewhere, and managed links that someone
replaced. It does not make `.orig` backups. To remove its links, preview with
`--yes --dry-run execstow delete`, then run `--yes execstow delete` or
`--yes del`. Removal uses envmaker's records, so it also works when a
repository is no longer available.

### Switch from existing Stow links

If your home directory already has links from an earlier single-repository
setup or from plain Stow, migrate them explicitly. `--from` names the
repository that owns the old links.

```mermaid
flowchart LR
    preview["migrate --from generic<br/>with --dry-run"] --> migrate["migrate --from generic<br/>with --yes"]
    migrate -->|success| done(["Stack links in place"])
    migrate -->|interrupted| inspect["recover inspect"]
    inspect --> resume["recover resume<br/>finish the switch"]
    inspect --> restore["recover restore<br/>go back to the old links"]
```

```bash
bash "$envmaker" --dry-run migrate --from generic
bash "$envmaker" --yes migrate --from generic
```

The switch is not atomic. If it stops halfway, run `recover inspect` and then
either `recover resume` or `recover restore`. The
[migration and recovery guide](docs/migrate_overlay.md) covers every step and
refusal.

## Things to know before you use it

- **Rules and hooks are programs.** Rule scripts and the `hostname` command run
  during selection, also in a preview. `--dry-run` stops envmaker from changing
  files; it does not sandbox those programs. Only register repositories you
  trust.
- **Post-stow hooks.** Executable files in `hooks/post-stow.d/` of a repository
  run in name order after a successful `stow` or `restow`, and in stack mode
  also after a `migrate` or an apply that changed nothing. Each gets the Stow
  action (`stow` or `restow`) as its argument and `DOTFILES_DIR` in its
  environment, plus `ENVMAKER_SOURCE_ID` in stack mode. Hooks never run
  in a preview, on deletion or during recovery. A failing hook prints a warning
  and does not undo the links.
- **Editing through a link edits the source.** Opening `~/.gitconfig` edits the
  file in the repository that provides it. Some editors save by replacing the
  link with a regular file. In single-repository mode, the next `stow` or
  `restow` moves that file aside as a `.orig` backup and restores the link, so
  copy your changes into the repository before you delete the backup. In stack
  mode, envmaker reports a conflict and leaves the file alone until you move it
  yourself.
- **Helper scripts.** `util/add-zsh-completion.sh` saves a Zsh completion into
  `parts/application/COMMAND/completions/` (in stack mode it needs
  `--source ID`, including with `--no-stow`). In single-repository mode it
  links the completion like `execstow`, with `--no-folding`, and first unfolds
  a `~/.shellinclude` that another package of the same repository folded. It
  refuses and keeps any other link or file in the way.
  Unfolding has the same limits as in `execstow`. It runs after the
  completion is saved and stops before Stow on a failure. Empty input fails
  before any link changes, and `--dry-run` changes no link. See the
  [shell rewrite utilities guide](util/README.md) for removing `function`
  keywords and converting aliases to functions.
- **Where data lives.** The configuration file is
  `${XDG_CONFIG_HOME:-$HOME/.config}/envmaker/config`. Ownership records
  and the operation journal are in
  `${XDG_STATE_HOME:-$HOME/.local/state}/envmaker`. Old records are kept;
  envmaker never deletes them automatically.
- **Two files in your home directory.** Every operation that changes links
  creates `~/.envmaker-lock` and `~/.envmaker-owner.json`. They
  prevent two envmaker runs from changing your home directory at once. Do not
  delete them.
- **Environment variables.** `ASSUME_YES=1` works like `--yes`.
  `STOW_VERSION=VERSION` selects `/opt/stow-VERSION/bin/stow`; see
  [prerequisites](docs/prerequisites.md). `ENVMAKER_STOW_EXEC=PATH`
  replaces the Stow executable only for the completion importer's direct Stow
  call in single-repository mode.

## Upgrading from earlier releases

If you previously used `dotfiletracker`, its configuration, state directory,
lock, and ownership file must be migrated to the `envmaker` names before normal
commands will run. While any legacy path exists
(`${XDG_CONFIG_HOME:-$HOME/.config}/dotfiletracker/config`,
`${XDG_STATE_HOME:-$HOME/.local/state}/dotfiletracker`,
`~/.dotfiletracker-lock`, or `~/.dotfiletracker-owner.json`), normal commands
refuse to run so old and new versions never silently use separate locks.

Preview and run the migration:

```bash
bash "$envmaker" --dry-run migrate-names
bash "$envmaker" --yes migrate-names
```

Both modes check for unfinished legacy operations, conflicting paths or
configurations, and a usable Stow executable and Perl interpreter. For an
active stack, they also check the installed Stow module and version and the
legacy link inventory. If the new config is a byte-identical regular file,
migration removes the legacy duplicate even when the `envmaker` config directory
is a symlink. Both modes refuse a symlink at the config file itself or two
paths that name the same config directory entry. For a config
move, both modes refuse symlinks (including dangling symlinks) and other
non-directory entries at the `envmaker` config directory path. The destination
directory or nearest existing parent must be writable and searchable.

Resolve an unfinished operation with `recover inspect` and `recover resume`
or `recover restore`. Apply holds the old lock exclusively while it checks
the installation, removes the old stack links, moves the configuration or
removes the legacy duplicate, and removes the old state, owner record, and
lock. It then reapplies under the `envmaker` names. An interrupted name
migration is safe to rerun.

Preview checks the current installation without simulating the Stow teardown
or planning the final reapply. For a config move, apply rechecks the destination
before writing. Changes after preview, filesystem errors during the migration, and
conflicts during reapply can still stop the run.

If that final reapply fails, the name migration itself has already finished
(in stack mode, the old links are already removed), so rerunning
`migrate-names` does not help. It exits with the reapply's status and prints
one stderr line with the exact commands. Fix the cause, for example a regular
file at a target path. If `bash "$envmaker" recover inspect` reports a pending
operation, resolve it with `recover resume` or `recover restore`. Then rerun
the printed `execstow stow` command from the same directory; it keeps the
`--dotfiles-dir` or `--source` options of the migration.

Environment variables were renamed without aliases:

- `ENVMAKER_SOURCE_ID` replaces `DOTFILETRACKER_SOURCE_ID`
- `ENVMAKER_STOW_EXEC` replaces `DOTFILETRACKER_STOW_EXEC`

Limit: running an older `dotfiletracker` version after migration recreates
legacy files, causing `envmaker` to refuse normal commands; see
[Recovering after an older version ran again](#recovering-after-an-older-version-ran-again).
`.dotfiletracker-*` home targets remain reserved alongside `.envmaker-*`.

Reference documentation:

- [Source registry](docs/source_registry.md): config format and source rules.
- [Overlay planner](docs/overlay_planner.md): how winners and conflicts are decided.
- [Overlay state and recovery](docs/overlay_state.md): records, journal and locks.
- [Migration and recovery](docs/migrate_overlay.md): switching from existing links.
- [Prerequisites](docs/prerequisites.md) and [testing](docs/testing.md).

### Recovering after an older version ran again

This case applies when an older `dotfiletracker` version ran after
`migrate-names` and recreated legacy paths: `~/.dotfiletracker-lock`,
`~/.dotfiletracker-owner.json`,
`${XDG_CONFIG_HOME:-$HOME/.config}/dotfiletracker/config` or
`${XDG_STATE_HOME:-$HOME/.local/state}/dotfiletracker`. envmaker then
refuses to run:

- Normal commands report
  `envmaker: Legacy dotfiletracker paths exist (...); run envmaker.sh migrate-names first`.
- If the new envmaker paths already exist, `migrate-names` refuses too, for
  example with `envmaker: Conflicting new lock exists:` followed by the path
  of `~/.envmaker-lock`.

Stop running both versions. Do not move or delete legacy or new paths by
hand: the old run may have written or removed links, and only a review of the
installation can tell which. Ask the maintainer of the installation for help.

## Development

Run the secret scan before committing. Use the [testing guide](docs/testing.md)
to select checks for the affected behavior. The full validation commands are:

```bash
python3 -I scripts/scan_public.py --root .
bash scripts/check_public.sh
```

The first scans for secrets with a pinned gitleaks version. The second checks
Bash syntax for `envmaker.sh` and `.sh` files under `bin/`, `util/`, `tests/`
and `scripts/`. It checks Perl syntax under `bin/`, runs ShellCheck on itself,
and runs the smoke and regression suites with temporary home directories.
Both fail on tool errors. The [scan policy](docs/public_scan.md) lists the
prerequisites that CI installs. Before each release, the maintainers also run
a private check for names and terms that must stay private.

## License

envmaker is released under the [MIT license](LICENSE). GNU Stow and the other
prerequisites keep their own licenses.
