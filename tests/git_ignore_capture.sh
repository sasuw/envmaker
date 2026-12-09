#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf '%s\n' 'Usage: git_ignore_capture.sh GIT_BINARY' \
    'Print a JSON capture of Git ignore and worktree queries on disposable repositories.' \
    'Run as an unprivileged user with Python 3.9+ and Perl.'
}

case "${1:-}" in
  -h | --help) usage; exit 0 ;;
esac
if [[ $# != 1 || $1 == -* ]]; then
  usage >&2
  exit 2
fi
if [[ $EUID == 0 ]]; then
  printf '%s\n' 'Run as an unprivileged user to capture the unreadable-ignore warning.' >&2
  exit 2
fi
if ! git_bin=$(type -P -- "$1"); then
  printf 'Git binary not found: %s\n' "$1" >&2
  exit 2
fi
if [[ $git_bin != /* ]]; then
  git_bin=$PWD/$git_bin
fi

script_dir=$(dirname -- "${BASH_SOURCE[0]}")
script_dir=$(CDPATH='' cd -- "$script_dir" && pwd -P)
# shellcheck source=tests/fixture_lifecycle.sh
source "$script_dir/fixture_lifecycle.sh"
fixture_suite envmaker-git-ignore. "$@"
mkdir "$TEST_ROOT/git-home" "$TEST_ROOT/captures"
cd -- "$TEST_ROOT"

run_git() {
  env -i PATH="$PATH" HOME="$TEST_ROOT/git-home" XDG_CONFIG_HOME="$TEST_ROOT/git-home/.config" \
    TMPDIR="$TMPDIR" GIT_CONFIG_NOSYSTEM=1 GIT_OPTIONAL_LOCKS=0 \
    GIT_CEILING_DIRECTORIES="$TEST_ROOT" LC_ALL=C "$git_bin" -c core.fsmonitor=false "$@"
}

capture() {
  local name=$1 rc=0
  shift
  run_git "$@" > "captures/$name.stdout" 2> "captures/$name.stderr" || rc=$?
  printf '%s\n' "$rc" > "captures/$name.exit"
}

capture_ignore() {
  capture "$1" -C "$2" ls-files -z --others --ignored --exclude-standard --directory
}

new_worktree() {
  run_git init --quiet --template= "$1"
}

new_worktree repo
capture version --version
capture worktree -C repo rev-parse --show-toplevel
capture_ignore empty_inventory repo

mkdir -p repo/wholly repo/tracked/deep repo/only-artifacts repo/mixed repo/nested
printf '%s\n' 'wholly/' 'tracked/' '*.pyc' > repo/.gitignore
touch repo/wholly/file repo/tracked/kept repo/tracked/deep/ignored \
  repo/only-artifacts/x.pyc repo/mixed/keep repo/mixed/x.pyc \
  repo/nested/drop repo/nested/keep.pyc $'repo/line\nbreak.pyc'
printf '%s\n' '*' '!keep.pyc' > repo/nested/.gitignore
run_git -C repo add -f -- tracked/kept nested/.gitignore
capture_ignore ignored_paths repo

# Git on macOS may change the spelling of this NFD filename in its output.
new_worktree unicode
run_git -C unicode config core.precomposeunicode true
printf '%s\n' '*.pyc' > unicode/.gitignore
touch 'unicode/keep' $'unicode/cafe\314\201.pyc'
capture_ignore precompose_unicode unicode

new_worktree unreadable
printf '%s\n' '*.pyc' > unreadable/.gitignore
touch unreadable/artifact.pyc
chmod 000 unreadable/.gitignore
if [[ -r unreadable/.gitignore ]]; then
  printf '%s\n' 'The fixture ignore file is still readable after chmod 000.' >&2
  exit 1
fi
capture_ignore unreadable_ignore unreadable

new_worktree corrupt
printf '%s\n' 'invalid index' > corrupt/.git/index
capture_ignore corrupt_index corrupt

mkdir plain
capture non_git -C plain rev-parse --show-toplevel
run_git init --quiet --template= --bare bare
capture bare -C bare rev-parse --show-toplevel
capture enclosing_worktree -C repo/mixed rev-parse --show-toplevel

captured_at=$(date -u +%FT%TZ)
platform=$(uname -sm)
perl -MJSON::PP -MEncode=decode -e '
  use strict;
  use warnings;

  sub read_bytes {
    my ($path) = @_;
    open my $fh, "<:raw", $path or die "$path: $!";
    return do { local $/; <$fh> } // "";
  }

  my ($root, $captured_at, $platform) = @ARGV;
  opendir my $dir, "captures" or die $!;
  my %cases;
  for my $file (readdir $dir) {
    next unless $file =~ /\A(\w+)\.exit\z/;
    my $name = $1;
    my $stem = "captures/$name";
    my %result = (exit => 0 + read_bytes("$stem.exit"));
    for my $stream (qw(stdout stderr)) {
      my $bytes = read_bytes("$stem.$stream");
      $bytes =~ s{\Q$root\E(?=/|[\r\n\x00\047\042]|\z)}{/PROBE}g;
      $result{$stream} = decode("ISO-8859-1", $bytes);
    }
    $cases{$name} = \%result;
  }
  print JSON::PP->new->ascii->canonical->pretty->encode({
    cases => \%cases, captured_at => $captured_at, platform => $platform,
  });
' "$TEST_ROOT" "$captured_at" "$platform"
