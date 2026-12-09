# Git ignore query captures

These are real Git responses to synthetic repositories created by
`tests/git_ignore_capture.sh`. The repositories contain no user data. The
captures record the UTC timestamp, platform, Git version response, and separate
stdout, stderr and exit status for each query. The test replays the responses
through the planner's worktree, version and ignore checks.

## Capture provenance

All three captures ran on the same x86_64 Linux workstation on 2026-12-09 UTC.
The host label in this public fixture is `linux-workstation`. The probe used a
fresh HOME and XDG config with system Git config and optional index writes
disabled, `LC_ALL=C`, and `-c core.fsmonitor=false`. The unprivileged user
observed the unreadable-ignore warning after setting the file mode to `000`.
The corrupt index contains deliberately invalid test bytes.

| Capture | Git binary                                                                                                |
| ------- | --------------------------------------------------------------------------------------------------------- |
| 2.34.1  | Upstream tag `v2.34.1`, commit `e9d7761bb94f20acc98824275e317fa82436c25d`, run through `bin-wrappers/git` |
| 2.47.3  | Upstream tag `v2.47.3`, commit `a52a24e03c8c711f1d5e252fba78f9276908129b`, run through `bin-wrappers/git` |
| 2.53.0  | Workstation Git on PATH                                                                                   |

Both upstream builds used GCC 15.2.0 and
`make CFLAGS='-O2 -Wall -std=gnu17' NO_CURL=1 NO_OPENSSL=1 NO_GETTEXT=1 NO_TCLTK=1 NO_PERL=1 git bin-wrappers/git`.
The source is available at <https://github.com/git/git>.

The only path substitution is `/PROBE` for the temporary root. The JSON
strings map each byte to the corresponding Unicode code point from 0 to 255.
Replay encodes the strings back to bytes, preserving NUL separators, embedded
newlines, directory slashes and Unicode filename spelling.

## Cases

- `worktree`, `enclosing_worktree`, `non_git` and `bare` capture
  `rev-parse --show-toplevel` from the corresponding source paths.
- `version` captures the Git version line used for the minimum version check.
- The other cases capture
  `ls-files -z --others --ignored --exclude-standard --directory`.
  `empty_inventory` uses a fresh worktree, and `ignored_paths` uses a wholly
  ignored directory, an ignored directory with a staged file and a deeper
  ignored subdirectory, an unignored untracked directory with only ignored files,
  a mixed directory, a nested negation and a filename with an embedded newline.
- `unreadable_ignore` captures exit 0 with a warning. `corrupt_index` captures
  exit 128. The planner rejects both responses.
- `precompose_unicode` sets `core.precomposeunicode=true` in a worktree with an
  ignored NFD filename. Linux Git returned its NFD bytes in all three captures.

## Version inventory

Package pages checked on 2026-12-09 identify the default distribution builds.
The upstream captures sample the floor, a middle version and the workstation
version. Native Apple Git and FreeBSD port captures are pending.

| Platform                    | Git version            | Source                                                   |
| --------------------------- | ---------------------- | -------------------------------------------------------- |
| Ubuntu 22.04 LTS (Jammy)    | 2.34.1                 | <https://packages.ubuntu.com/en/git>                     |
| Debian 12 (oldstable)       | 2.39.5                 | <https://packages.debian.org/oldstable/git>              |
| Ubuntu 24.04 LTS (Noble)    | 2.43.0                 | <https://packages.ubuntu.com/en/git>                     |
| Debian 13 (stable)          | 2.47.3                 | <https://packages.debian.org/stable/git>                 |
| Ubuntu 26.04 LTS (Resolute) | 2.53.0                 | <https://packages.ubuntu.com/en/git>                     |
| Apple Xcode 27-era CLT      | 2.54.0 (Apple Git-157) | <https://mac.install.guide/commandlinetools/xcrun-error> |
| FreeBSD default Git port    | 2.56.1                 | <https://dev.freshports.org/devel/git/>                  |

Apple publishes [Command Line Tools package information](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools).
The Apple Git version in the table comes from a public CLT version reading.
The exact Git build in the current CLT package has not been verified directly.

For a native Apple Git capture, run this from the checkout as an unprivileged
user with the Command Line Tools installed:

```bash
env -u BASH_ENV -u ENV /bin/bash tests/git_ignore_capture.sh /Library/Developer/CommandLineTools/usr/bin/git
```
