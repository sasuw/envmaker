#!/usr/bin/env bash

set -euo pipefail

REPO_ROOT="$(
    cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1
    pwd -P
)"
ENVMAKER_SH="${REPO_ROOT}/envmaker.sh"
ADD_COMPLETION_SH="${REPO_ROOT}/util/add-zsh-completion.sh"
# shellcheck source=tests/fixture_lifecycle.sh
source "$REPO_ROOT/tests/fixture_lifecycle.sh"
fixture_suite envmaker-legacy. "$@"
REGRESSION_ROOT=$TEST_ROOT
export HOME="$REGRESSION_ROOT/home"
export XDG_CONFIG_HOME="$HOME/.config" XDG_STATE_HOME="$HOME/.local/state"
export XDG_DATA_HOME="$HOME/.local/share" XDG_CACHE_HOME="$HOME/.cache"
mkdir -p "$HOME"

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local message="$3"

    if [[ "$haystack" != *"$needle"* ]]; then
        echo "ASSERTION FAILED: $message"
        echo "Expected to find: $needle"
        exit 1
    fi
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local message="$3"

    if [[ "$haystack" == *"$needle"* ]]; then
        echo "ASSERTION FAILED: $message"
        echo "Did not expect to find: $needle"
        exit 1
    fi
}

fail() {
    echo "ASSERTION FAILED: $1"
    exit 1
}

write_dotfiles_config() {
    local test_home="$1"
    local dotfiles_dir="$2"

    mkdir -p "${test_home}/.config/envmaker"
    printf 'dotfiles_dir=%s\n' "$dotfiles_dir" > "${test_home}/.config/envmaker/config"
}

assert_tmpdir_only_sentinel() {
    local run_tmpdir="$1"
    local sentinel_name="$2"
    local context="$3"
    local entry
    local found_sentinel=0
    local unexpected=()

    while IFS= read -r -d '' entry; do
        entry="${entry##*/}"
        if [[ "$entry" == "$sentinel_name" ]]; then
            found_sentinel=1
        else
            unexpected+=("$entry")
        fi
    done < <(find "$run_tmpdir" -mindepth 1 -maxdepth 1 -print0)

    [[ $found_sentinel -eq 1 ]] || fail "${context}: unrelated sentinel ${sentinel_name} must remain in TMPDIR"
    if ((${#unexpected[@]} > 0)); then
        fail "${context}: unexpected temporary entries left in TMPDIR: ${unexpected[*]}"
    fi
}

assert_cli_json() {
    python3 -I -c '
import json
import sys

result = json.load(sys.stdin)
expected = json.loads(sys.argv[1])
actual = {key: result[key] for key in expected}
if json.dumps(actual, sort_keys=True) != json.dumps(expected, sort_keys=True):
    raise SystemExit(f"expected {expected!r}, got {actual!r}")
' "$2" <<< "$1"
}

test_legacy_cli_output_formats() (
    local case_dir output target subcommand help
    case_dir=$(mktemp -d "$TMPDIR/case.XXXXXX")
    # shellcheck disable=SC2030 # Keep each CLI fixture's environment local.
    export HOME="$case_dir/home" XDG_CONFIG_HOME="$case_dir/config" XDG_STATE_HOME="$case_dir/state"
    local repo="$case_dir/source"
    local cli=(bash "$ENVMAKER_SH")
    local legacy=("--dotfiles-dir" "$repo")
    mkdir -p "$HOME" "$repo/parts" "$repo/common/pkg" "$repo/hooks/post-stow.d"
    printf 'source\n' > "$repo/common/pkg/.setting"
    printf '%s\n' '#!/bin/sh' 'printf "hook wrote to stdout\n"' > "$repo/hooks/post-stow.d/10-print"
    chmod +x "$repo/hooks/post-stow.d/10-print"

    output=$("${cli[@]}" --json --help)
    assert_contains "$output" 'Usage:' 'global help remains text with --json'
    for subcommand in init migrate-names; do
        help=$("${cli[@]}" "$subcommand" --help)
        assert_contains "${help%%$'\n'*}" '[--json]' "$subcommand help advertises --json"
        if "${cli[@]}" --json "$subcommand" unexpected extra >"$case_dir/stdout" 2>"$case_dir/stderr"; then
            fail "$subcommand accepted extra arguments"
        fi
        [[ ! -s "$case_dir/stdout" ]] || fail "$subcommand usage error must leave stdout empty"
        assert_contains "$(<"$case_dir/stderr")" "${help%%$'\n'*}" "$subcommand error usage matches help"
    done
    output=$("${cli[@]}" --json --dry-run init "$case_dir/new repo" 2>"$case_dir/stderr")
    assert_cli_json "$output" '{"command":"init","dry_run":true}'
    [[ ! -e "$case_dir/new repo" ]] || fail 'init preview created the destination'
    output=$("${cli[@]}" init "$case_dir/new repo")
    assert_contains "$output" 'Initialized dotfiles repository' 'init defaults to text'
    output=$("${cli[@]}" --json init "$case_dir/other repo")
    assert_cli_json "$output" '{"command":"init","dry_run":false}'
    [[ -d "$case_dir/other repo/.git" ]] || fail 'JSON init did not initialize a Git repository'
    output=$("${cli[@]}" --json migrate-names)
    assert_cli_json "$output" '{"command":"migrate-names","noop":true,"migrated":false,"reapply":false}'

    output=$("${cli[@]}" "${legacy[@]}" listdirs)
    assert_contains "$output" "$repo/common" 'legacy listdirs presents selected directories'
    output=$("${cli[@]}" "${legacy[@]}" --json --debug listdirs 2>"$case_dir/stderr")
    assert_cli_json "$output" "{\"mode\":\"legacy\",\"directories\":[{\"path\":\"$repo/common\",\"source_id\":null,\"exists\":true}]}"
    assert_contains "$(<"$case_dir/stderr")" 'Debug mode on' 'debug output goes to stderr'
    output=$("${cli[@]}" "${legacy[@]}" ls)
    assert_contains "$output" 'No links managed' 'empty legacy ls explains the result'
    output=$("${cli[@]}" "${legacy[@]}" --json ls)
    assert_cli_json "$output" '{"paths":[],"count":0}'
    output=$("${cli[@]}" "${legacy[@]}" --json --yes --verbose --dry-run execstow stow 2>"$case_dir/stderr")
    assert_cli_json "$output" '{"action":"stow","dry_run":true,"file_count":1,"changed_count":null}'
    [[ ! -L "$HOME/.setting" ]] || fail 'legacy stow preview applied a link'
    output=$("${cli[@]}" "${legacy[@]}" --json --yes --debug execstow stow 2>"$case_dir/stderr")
    assert_cli_json "$output" '{"action":"stow","dry_run":false,"file_count":1,"changed_count":1}'
    assert_contains "$(<"$case_dir/stderr")" 'hook wrote to stdout' 'legacy hook output goes to stderr'

    target="$HOME/.setting"
    output=$("${cli[@]}" "${legacy[@]}" --json ls)
    assert_cli_json "$output" "{\"paths\":[\"$target\"],\"count\":1}"
    output=$("${cli[@]}" "${legacy[@]}" --json --yes --dry-run del 2>"$case_dir/stderr")
    assert_cli_json "$output" "{\"paths\":[\"$target\"],\"dry_run\":true,\"removed_count\":0}"
    [[ -L "$target" ]] || fail 'legacy delete preview removed a link'

    # Keep only stdin and diagnostics on the PTY, with the result in its own file.
    # shellcheck disable=SC2016 # The fixture Bash process expands these values.
    printf '%s\n' 'exec "$@" > "$CLI_TEST_STDOUT"' > "$case_dir/redirect"
    output=$(CLI_TEST_STDOUT="$case_dir/stdout" ASSUME_YES=0 \
        python3 -I "$REPO_ROOT/tests/pty_confirm.py" 'Do you wish to continue?' - y -- \
        bash "$case_dir/redirect" "${cli[@]}" "${legacy[@]}" --json del)
    assert_contains "$output" 'Continuing...' 'legacy JSON confirmation writes diagnostics to the terminal'
    assert_contains "$output" "$target" 'legacy confirmation shows the link to be removed'
    assert_cli_json "$(<"$case_dir/stdout")" "{\"paths\":[\"$target\"],\"dry_run\":false,\"removed_count\":1}"
    [[ ! -L "$target" ]] || fail 'confirmed legacy deletion left the link in place'
)

test_stack_cli_output_formats() (
    local case_dir output target
    case_dir=$(mktemp -d "$TMPDIR/case.XXXXXX")
    # shellcheck disable=SC2031 # This fixture sets its own environment.
    export HOME="$case_dir/home" XDG_CONFIG_HOME="$case_dir/config" XDG_STATE_HOME="$case_dir/state"
    local source="$case_dir/source"
    local cli=(bash "$ENVMAKER_SH")
    mkdir -p "$HOME" "$XDG_CONFIG_HOME/envmaker" "$source/parts" "$source/common/pkg" "$source/hooks/post-stow.d"
    printf 'source.demo=%s\n' "$source" > "$XDG_CONFIG_HOME/envmaker/config"
    printf 'source\n' > "$source/common/pkg/.setting"
    printf '%s\n' '#!/bin/sh' 'printf "stack hook wrote to stdout\n"' > "$source/hooks/post-stow.d/10-print"
    chmod +x "$source/hooks/post-stow.d/10-print"

    output=$("${cli[@]}" listdirs)
    assert_contains "$output" "demo:$source/common" 'stack listdirs qualifies text paths'
    output=$("${cli[@]}" --json --verbose listdirs 2>"$case_dir/stderr")
    assert_cli_json "$output" "{\"mode\":\"stack\",\"directories\":[{\"path\":\"$source/common\",\"source_id\":\"demo\",\"exists\":true}]}"
    output=$("${cli[@]}" --dry-run execstow restow)
    assert_contains "$output" 'Overlay apply preview.' 'stack preview defaults to text'
    [[ ! -e "$XDG_STATE_HOME/envmaker" ]] || fail 'stack preview created state'
    if ASSUME_YES=0 "${cli[@]}" --json execstow stow </dev/null >"$case_dir/stdout" 2>"$case_dir/stderr"; then
        fail 'noninteractive stack stow without confirmation succeeded'
    fi
    [[ ! -s "$case_dir/stdout" ]] || fail 'failed stack confirmation contaminated stdout'
    assert_contains "$(<"$case_dir/stderr")" 'confirmation required' 'confirmation refusal goes to stderr'
    output=$("${cli[@]}" --json --verbose --yes execstow stow 2>"$case_dir/stderr")
    python3 -I -c 'import json, sys; result = json.load(sys.stdin); assert result["generation"] and result["operation"]' <<< "$output"
    assert_contains "$(<"$case_dir/stderr")" 'stack hook wrote to stdout' 'stack hook output goes to stderr'
    assert_contains "$(<"$case_dir/stderr")" 'Stow transition:' 'stack verbose diagnostics go to stderr'
    output=$("${cli[@]}" execstow restow 2>"$case_dir/stderr")
    assert_contains "$output" 'already up to date' 'stack no-op defaults to a text outcome'
    target="$HOME/.setting"
    mv "$source" "$source-gone"
    output=$("${cli[@]}" --json --yes --dry-run del)
    assert_cli_json "$output" '{"kind":"overlay-delete-preview","stow_simulation":false}'
    [[ -L "$target" ]] || fail 'stack deletion preview removed a link'
    output=$("${cli[@]}" --json --yes execstow delete)
    assert_cli_json "$output" '{"generation":null}'
    [[ ! -L "$target" ]] || fail 'stack delete did not remove the recorded link'
)

test_debug_does_not_imply_dry_run() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/parts/ostype/linux"
    mkdir -p "${dotfiles_dir}/parts/ostype/macos"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" -d listdirs
    )"

    assert_contains "$output" "Debug mode on" "debug output should be enabled"
    assert_not_contains \
        "$output" \
        "Running in dry run mode, no real changes are made." \
        "--debug alone must not announce dry-run mode"
}

test_config_file_sets_dotfiles_directory() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${test_home}/dotfiles"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common"
    mkdir -p "${test_home}/.config/envmaker"
    # shellcheck disable=SC2016 # The config expands HOME when read.
    printf '%s\n' 'dotfiles_dir="$HOME/dotfiles"' > "${test_home}/.config/envmaker/config"

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" listdirs
    )"

    assert_contains "$output" "${dotfiles_dir}/common" "listdirs should use the configured dotfiles directory and expand HOME"
}

test_dotfiles_directory_argument_is_required_without_config() {
    local tmpdir
    local test_home
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    mkdir -p "$test_home"

    if output="$(HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" listdirs 2>&1)"; then
        echo "ASSERTION FAILED: listdirs should fail without config or --dotfiles-dir"
        exit 1
    fi

    assert_contains "$output" "Dotfiles directory is not configured." "missing config should produce a clear error"
    assert_contains "$output" "--dotfiles-dir PATH" "missing config error should mention the argument fallback"
}

test_dotfiles_directory_argument_sets_dotfiles_directory() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/argument-dotfiles"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common"

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --dotfiles-dir "$dotfiles_dir" listdirs
    )"

    assert_contains "$output" "${dotfiles_dir}/common" "listdirs should use --dotfiles-dir when no config exists"
}

test_backup_scan_recursively_checks_nested_package_files() {
    local tmpdir
    local test_home
    local workdir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    workdir="${tmpdir}/packages"

    mkdir -p "$test_home/.m2" "$workdir/shellpkg" "$workdir/mvn/settings/.m2"
    printf 'existing shell rc\n' > "$test_home/.zshrc"
    printf 'existing m2 settings\n' > "$test_home/.m2/settings.xml"
    printf 'package shell rc\n' > "$workdir/shellpkg/.zshrc"
    printf 'package m2 settings\n' > "$workdir/mvn/settings/.m2/settings.xml"
    printf '# ignored by stow\n' > "$workdir/mvn/settings/.stow-local-ignore"

    # The shared preparation walk (bin/stow_prepare.pl) that execstow runs.
    output="$(
        with_test_home "$test_home" env REPO_ROOT="$REPO_ROOT" REPO_DIR="$tmpdir" WORKDIR="$workdir" bash <<'EOF'
set -euo pipefail
source "$REPO_ROOT/bin/source_registry.sh"
source "$REPO_ROOT/bin/stow_bridge.sh"
report="$(mktemp)"
dft_prepare_legacy_stow "$REPO_DIR" "$WORKDIR" "$HOME" 1 0 1 "$report" shellpkg
printf 'top_%s\n' "$(grep backups= "$report")"
dft_prepare_legacy_stow "$REPO_DIR" "$WORKDIR/mvn" "$HOME" 1 0 1 "$report" settings
printf 'nested_%s\n' "$(grep backups= "$report")"
EOF
    )"

    assert_contains "$output" "top_backups=1" "top-level conflicts should still be detected"
    assert_contains "$output" "Would back up existing file ${test_home}/.zshrc" "top-level backup output should mention the conflicting file"
    assert_contains "$output" "nested_backups=1" "nested package files must trigger backup scanning"
    assert_contains "$output" "Would back up existing file ${test_home}/.m2/settings.xml" "nested conflicts must be announced for backup"
    assert_not_contains "$output" ".stow-local-ignore" "the ignore file is never a conflict"
    [[ -f "$test_home/.m2/settings.xml" ]] || fail "dry run must not move the conflicting file"
    [[ ! -e "$test_home/.m2/settings.xml.orig" ]] || fail "dry run must not create a backup file"

    # Perform a real backup run to verify nested file is moved
    output="$(
        with_test_home "$test_home" env REPO_ROOT="$REPO_ROOT" REPO_DIR="$tmpdir" WORKDIR="$workdir" bash <<'EOF'
set -euo pipefail
source "$REPO_ROOT/bin/source_registry.sh"
source "$REPO_ROOT/bin/stow_bridge.sh"
report="$(mktemp)"
dft_prepare_legacy_stow "$REPO_DIR" "$WORKDIR/mvn" "$HOME" 0 0 1 "$report" settings
grep backups= "$report"
EOF
    )"
    assert_contains "$output" "backups=1" "the real run must back up one file"
    [[ -f "$test_home/.m2/settings.xml.orig" ]] || fail "real run must move conflicting nested file to .orig"
    [[ "$(<"$test_home/.m2/settings.xml.orig")" == "existing m2 settings" ]] || fail "backup file content must match original"
    [[ ! -e "$test_home/.m2/settings.xml" ]] || fail "original conflicting path must no longer exist"
}

test_restow_preserves_files_reached_through_folded_directory_symlinks() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local package_file
    local target_file
    local stow_bin
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    package_file="${dotfiles_dir}/common/foldedpkg/.config/foldedapp/config.toml"
    target_file="${test_home}/.config/foldedapp/config.toml"
    stow_bin="/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow"

    mkdir -p "${dotfiles_dir}/parts" "$(dirname "$package_file")"
    printf 'package config contents\n' > "$package_file"

    # $HOME/.config already real (as it would be once other packages are
    # stowed there), so real Stow folds only the next level down:
    # .config/foldedapp becomes a symlink straight into the package instead
    # of a real directory containing a per-file symlink. Bootstrapped with
    # the real stow binary directly, bypassing envmaker's own "stow" mkdir
    # pre-pass (which forces every directory in the package tree real and
    # would prevent folding) -- this reproduces the folded precondition the
    # way it actually accumulates in production, where only "restow" runs
    # against a package after its first stow.
    mkdir -p "${test_home}/.config"
    (cd "${dotfiles_dir}/common" && HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" "$stow_bin" --target="$test_home" --stow foldedpkg)

    [[ -L "${test_home}/.config/foldedapp" ]] || {
        echo "ASSERTION FAILED: precondition setup must create a folded directory symlink"
        exit 1
    }
    [[ "$target_file" -ef "$package_file" ]] || {
        echo "ASSERTION FAILED: precondition setup must make the target resolve to the package file"
        exit 1
    }

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --dotfiles-dir "$dotfiles_dir" --debug --yes execstow restow </dev/null
    )"

    assert_contains "$output" "--restow" "restow must actually run stow rather than skip it"
    assert_not_contains "$output" "Skipping Stow simulation" "restow must not be skipped for an already-folded target"
    assert_not_contains "$output" "Backing up existing file ${target_file}" "an already-stowed file reached through a folded directory symlink must not be treated as a conflict"

    [[ -f "$package_file" ]] || {
        echo "ASSERTION FAILED: package file must still exist after restow"
        exit 1
    }
    [[ "$(<"$package_file")" == "package config contents" ]] || {
        echo "ASSERTION FAILED: package file contents must be unchanged after restow"
        exit 1
    }
    [[ ! -e "${package_file}.orig" ]] || {
        echo "ASSERTION FAILED: restow must not create a .orig backup inside the package"
        exit 1
    }
    [[ "$target_file" -ef "$package_file" ]] || {
        echo "ASSERTION FAILED: target must still resolve to the package file after restow"
        exit 1
    }
}

test_restow_unfolds_directory_symlink_owned_by_another_part() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local owner_file
    local other_file
    local shared_dir
    local stow_bin
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    owner_file="${dotfiles_dir}/common/ownerpkg/.config/environment.d/90-owner.conf"
    other_file="${dotfiles_dir}/parts/role/otherpkg/.config/environment.d/89-other.conf"
    shared_dir="${test_home}/.config/environment.d"
    stow_bin="/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow"

    mkdir -p "$(dirname "$owner_file")" "$(dirname "$other_file")" "${dotfiles_dir}/rules"
    printf 'owner\n' > "$owner_file"
    printf 'other\n' > "$other_file"
    printf '#!/usr/bin/env bash\nexit 0\n' > "${dotfiles_dir}/rules/role"
    chmod +x "${dotfiles_dir}/rules/role"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    # common/ is its own Stow directory and is processed after parts/role,
    # so its folded link is foreign to the role part when that is stowed --
    # a cross-package folded-directory ownership case.
    mkdir -p "${test_home}/.config"
    (cd "${dotfiles_dir}/common" && HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" "$stow_bin" --target="$test_home" --stow ownerpkg)
    [[ -L "$shared_dir" ]] || fail "precondition setup must fold .config/environment.d into the common part"

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes --dry-run execstow restow </dev/null 2>&1
    )" || fail "dry-run restow must succeed when another part owns a folded directory (output: ${output})"
    assert_contains "$output" "Would unfold directory symlink ${shared_dir}" "dry-run must announce the unfold"
    assert_not_contains "$output" "not owned by stow" "dry-run must not run into the Stow conflict"
    [[ -L "$shared_dir" ]] || fail "dry-run must leave the folded symlink in place"

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow restow </dev/null 2>&1
    )" || fail "restow must succeed when another part owns a folded directory (output: ${output})"
    assert_contains "$output" "Unfolding directory symlink ${shared_dir}" "a real run must report the unfold"
    assert_not_contains "$output" "not owned by stow" "restow must not hit the Stow conflict"

    [[ -d "$shared_dir" && ! -L "$shared_dir" ]] || fail "the shared directory must become a real directory"
    [[ "${shared_dir}/90-owner.conf" -ef "$owner_file" ]] || fail "the owning part's file must stay linked"
    [[ "${shared_dir}/89-other.conf" -ef "$other_file" ]] || fail "the other part's file must be linked"
    [[ "$(readlink "${shared_dir}/90-owner.conf")" != /* ]] || fail "unfolded entries must use relative links like Stow"

    # A second restow must be a no-op that Stow accepts as its own links.
    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow restow </dev/null 2>&1
    )" || fail "a second restow must succeed (output: ${output})"
    assert_not_contains "$output" "Unfolding" "nothing is left to unfold on the second run"
    assert_not_contains "$output" "changed)" "the second restow must not change links"
}

test_restow_does_not_fold_new_directories() {
    local tmpdir
    local test_home
    local dotfiles_dir

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/newpkg/.config/newapp" "${test_home}/.config"
    printf 'new\n' > "${dotfiles_dir}/common/newpkg/.config/newapp/config"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    # restow, unlike stow, does not pre-create target directories, so
    # without --no-folding Stow would link .config/newapp as one symlink.
    HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow restow >/dev/null </dev/null

    [[ -d "${test_home}/.config/newapp" && ! -L "${test_home}/.config/newapp" ]] \
        || fail "restow must create a real directory instead of folding it"
    [[ -L "${test_home}/.config/newapp/config" ]] || fail "restow must link the file itself"
}

test_non_interactive_without_yes_aborts_with_error() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local run_tmpdir
    local sentinel_content
    local status
    local stdout_file
    local stderr_file
    local stdout
    local stderr

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    run_tmpdir="${tmpdir}/run-tmp"
    stdout_file="${tmpdir}/stdout"
    stderr_file="${tmpdir}/stderr"
    mkdir -p "${dotfiles_dir}/parts/ostype/linux/pkg1" "${dotfiles_dir}/common/basepkg" "$run_tmpdir"
    printf 'keep\n' > "${run_tmpdir}/sentinel.txt"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    status=0
    TMPDIR="$run_tmpdir" HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --dry-run execstow stow </dev/null >"$stdout_file" 2>"$stderr_file" || status=$?

    stdout="$(<"$stdout_file")"
    stderr="$(<"$stderr_file")"
    [[ $status -eq 1 ]] || fail "non-interactive execstow without --yes should exit 1 (got $status)"
    assert_contains \
        "$stderr" \
        "envmaker.sh: confirmation required but stdin is not a TTY; pass --yes to continue" \
        "non-interactive confirmation without --yes should output actionable stderr message"
    assert_no_err_trap_trace "$stdout" "$stderr" "non-interactive refusal without --yes"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "non-interactive refusal without --yes"
    sentinel_content="$(<"${run_tmpdir}/sentinel.txt")"
    [[ "$sentinel_content" == "keep" ]] || fail "unrelated sentinel content must stay unchanged"
}

test_non_interactive_with_yes_and_batch_flags() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local flag
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/parts/ostype/linux/pkg1" "${dotfiles_dir}/common/basepkg"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    for flag in "--yes" "-y" "--batch" "-b"; do
        output="$(
            HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --dry-run "$flag" execstow stow </dev/null
        )"
        assert_contains "$output" "Dotfiles to process:" "execstow with $flag should process packages"
        assert_contains "$output" "Simulating stow" "execstow with $flag should simulate stow in dry-run mode"
    done

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" ASSUME_YES=1 TERM=dumb bash "$ENVMAKER_SH" --dry-run execstow stow </dev/null
    )"
    assert_contains "$output" "Dotfiles to process:" "execstow with ASSUME_YES=1 should process packages"
    assert_contains "$output" "Simulating stow" "execstow with ASSUME_YES=1 should simulate stow in dry-run mode"
}

test_restow_reports_only_changes() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg"
    printf 'test content\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    # Establish the baseline: a real (non-dry-run) stow.
    HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow stow >/dev/null </dev/null

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow restow </dev/null
    )"
    assert_not_contains "$output" "Dotfiles to process:" "restowing an already-synced tree must not print the discovery table in normal mode"
    assert_not_contains "$output" "with command" "restowing an already-synced tree must not print the per-package stow announcement in normal mode"
    assert_contains "$output" "Processed 1 file(s) in 1 package(s) across 1 directory." "normal mode must still show a summary of what was processed, even with no changes"

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --debug --yes execstow restow </dev/null
    )"
    assert_contains "$output" "Dotfiles to process:" "--debug must keep showing the discovery table"
    assert_contains "$output" "with command" "--debug must keep showing the per-package stow announcement"
    assert_contains "$output" "Processed 1 file(s) in 1 package(s) across 1 directory." "--debug must still show the processed-files summary"
}

test_verbose_flag_restores_full_output() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg"
    printf 'test content\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow stow >/dev/null </dev/null

    # Without --verbose, a normal restow on an already-synced tree stays quiet.
    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow restow </dev/null
    )"
    assert_not_contains "$output" "Dotfiles to process:" "restow without --verbose must not print the discovery table"
    assert_not_contains "$output" "with command" "restow without --verbose must not print the per-package stow announcement"

    # --verbose and its short form -v both restore the pre-quiet-mode output.
    for flag in "--verbose" "-v"; do
        output="$(
            HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" "$flag" --yes execstow restow </dev/null
        )"
        assert_contains "$output" "Dotfiles to process:" "$flag must show the discovery table"
        assert_contains "$output" "with command" "$flag must show the per-package stow announcement"
        assert_contains "$output" "Processed 1 file(s) in 1 package(s) across 1 directory." "$flag must still show the processed-files summary"
    done
}

test_stow_reports_linked_files_in_normal_mode() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg"
    printf 'test content\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow stow </dev/null
    )"
    assert_contains "$output" "Linked ${test_home}/.testrc" "fresh stow must report the newly linked target in normal mode"
    assert_contains "$output" "Processed 1 file(s) in 1 package(s) across 1 directory (1 changed)." "fresh stow summary must count the real change"
}

test_restow_reports_no_changes_for_synced_tree() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg"
    printf 'test content\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow stow >/dev/null </dev/null

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow restow </dev/null
    )"
    assert_not_contains "$output" "Linked " "no-op restow must not report Linked lines"
    assert_not_contains "$output" "Unlinked " "no-op restow must not report Unlinked lines"
    assert_not_contains "$output" "Relinked " "no-op restow must not report Relinked lines"
    assert_not_contains "$output" "changed)" "no-op restow summary must not claim changes"
    assert_contains "$output" "Processed 1 file(s) in 1 package(s) across 1 directory." "no-op restow must still show the plain summary line"
}

test_delete_reports_unlinked_files() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg"
    printf 'test content\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow stow >/dev/null </dev/null

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow delete </dev/null
    )"
    assert_contains "$output" "Unlinked ${test_home}/.testrc" "delete must report the removed target in normal mode"
    assert_contains "$output" "Processed 1 file(s) in 1 package(s) across 1 directory (1 changed)." "delete summary must count the real change"
    [[ ! -e "${test_home}/.testrc" && ! -L "${test_home}/.testrc" ]] || {
        echo "ASSERTION FAILED: delete must actually remove the target symlink"
        exit 1
    }
}

test_report_link_changes_flags_unlink_outside_delete_and_detects_relink() {
    local tmpdir
    local helper_source
    local before_file
    local after_file
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    helper_source="${tmpdir}/report_link_changes.sh"
    before_file="${tmpdir}/before"
    after_file="${tmpdir}/after"

    sed -n '/^report_link_changes() {$/,/^}$/p' "$ENVMAKER_SH" > "$helper_source"

    # /home/user/.stale was linked before and unexpectedly unlinked by a
    # non-delete run; /home/user/.moved was linked to pkgA's entry before and
    # now resolves to pkgB's entry (a relink); /home/user/.same is unchanged.
    printf '/home/user/.stale\tlinked:/dotfiles/pkgA/.stale\n' > "$before_file"
    printf '/home/user/.moved\tlinked:/dotfiles/pkgA/.moved\n' >> "$before_file"
    printf '/home/user/.same\tlinked:/dotfiles/pkgA/.same\n' >> "$before_file"

    printf '/home/user/.stale\tunlinked\n' > "$after_file"
    printf '/home/user/.moved\tlinked:/dotfiles/pkgB/.moved\n' >> "$after_file"
    printf '/home/user/.same\tlinked:/dotfiles/pkgA/.same\n' >> "$after_file"

    output="$(
        bash -c '
            set -euo pipefail
            source "$1"
            bold=""
            boldend=""
            changed_file_count=0
            report_link_changes "$2" "$3" "restow"
            echo "changed_file_count=${changed_file_count}"
        ' _ "$helper_source" "$before_file" "$after_file"
    )"

    assert_contains "$output" "Unlinked /home/user/.stale (unexpected outside delete)" \
        "an unlink outside 'delete' must be flagged as unexpected"
    assert_contains "$output" "Relinked /home/user/.moved" \
        "a target resolving to a different package entry must be reported as Relinked"
    assert_not_contains "$output" ".same" \
        "an unchanged target must not be reported"
    assert_contains "$output" "changed_file_count=2" \
        "only the two real changes must be counted"
}

test_restow_never_prompts_for_confirmation() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg"
    printf 'test content\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow stow >/dev/null </dev/null

    # Unlike stow/delete, restow must proceed without --yes even on a
    # non-TTY stdin: the interactive `restow` shell alias runs this with no
    # flags, and a confirmation prompt with nothing to confirm against
    # (the discovery table is hidden in normal mode) is just blind noise.
    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" execstow restow </dev/null 2>&1
    )"
    assert_not_contains "$output" "Do you wish to continue?" "restow must not prompt for confirmation"
    assert_not_contains "$output" "confirmation required but stdin is not a TTY" "restow must not require --yes on non-TTY stdin"
}

test_confirm_continue_helper_directly() {
    local helper_source="${REPO_ROOT}/bin/common.sh"
    local output

    output="$(
        ASSUME_YES=1 bash -c "source '$helper_source'; confirm_continue" </dev/null 2>&1
    )"
    if [[ -n "$output" ]]; then
        echo "ASSERTION FAILED: ASSUME_YES=1 confirm_continue should return silently"
        echo "Got output: $output"
        exit 1
    fi

    if output="$(
        bash -c "source '$helper_source'; confirm_continue" </dev/null 2>&1
    )"; then
        echo "ASSERTION FAILED: confirm_continue without TTY should fail"
        exit 1
    fi
    assert_contains \
        "$output" \
        "envmaker.sh: confirmation required but stdin is not a TTY; pass --yes to continue" \
        "confirm_continue should output actionable error on non-TTY"
}

test_post_stow_hooks_run_after_real_stow_only() {
    local tmpdir test_home dotfiles_dir hooks_dir marker output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    hooks_dir="${dotfiles_dir}/hooks/post-stow.d"
    marker="${tmpdir}/hook_ran"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg" "$hooks_dir"
    printf 'test content\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    {
        printf '#!/usr/bin/env bash\n'
        # shellcheck disable=SC2016 # Generate literal variables for the hook.
        printf 'printf "%%s %%s\\n" "$1" "$DOTFILES_DIR" >> "%s"\n' "$marker"
        printf 'echo "hook says hello"\n'
    } > "${hooks_dir}/10-probe"
    chmod +x "${hooks_dir}/10-probe"

    # A non-executable file in the hook directory must be ignored, not run.
    printf '#!/usr/bin/env bash\ntouch "%s.bad"\n' "$marker" > "${hooks_dir}/20-not-executable"
    chmod -x "${hooks_dir}/20-not-executable"

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes --dry-run execstow stow </dev/null
    )"
    if [[ -e "$marker" ]]; then
        fail "post-stow hooks must not run in dry-run"
    fi

    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow stow </dev/null
    )"
    assert_contains "$output" "hook says hello" "a real stow must run the post-stow hook"
    assert_contains "$(cat "$marker")" "stow ${dotfiles_dir}" "the hook receives the stow command and DOTFILES_DIR"
    if [[ -e "${marker}.bad" ]]; then
        fail "a non-executable file in hooks/post-stow.d must not be run"
    fi
}

test_failing_post_stow_hook_warns_but_preserves_stow_status() {
    local tmpdir test_home dotfiles_dir hooks_dir output status

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    hooks_dir="${dotfiles_dir}/hooks/post-stow.d"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg" "$hooks_dir"
    printf 'test content\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    printf '#!/usr/bin/env bash\necho "something is wrong" >&2\nexit 3\n' > "${hooks_dir}/10-fails"
    chmod +x "${hooks_dir}/10-fails"

    status=0
    output="$(
        HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes execstow stow </dev/null 2>&1
    )" || status=$?

    # Stow itself succeeded; a hook's opinion must not turn that into a failure.
    if [[ $status -ne 0 ]]; then
        fail "a failing post-stow hook must not change envmaker's exit status (got ${status})"
    fi
    assert_contains "$output" "Warning: post-stow hook 10-fails reported a problem (exit 3)." "a failing hook must be reported"
    assert_contains "$output" "Linked ${test_home}/.testrc" "the stow result must still be reported"
}

test_checkout_registration_applies_only() (
    local work home root config mode key action checkout entry
    work=$(mktemp -d "$TMPDIR/case.XXXXXX")
    checkout="$work/envmaker with 'single' and \"double\" quotes"
    mkdir -p "$checkout"
    cp -R "$REPO_ROOT/bin" "$REPO_ROOT/templates" "$ENVMAKER_SH" "$checkout/"
    ln -s "$checkout" "$work/tool alias"
    entry="envmaker.checkout=\"$checkout\""
    root="$work/dotfiles"
    mkdir -p "$root/common/app" "$root/parts"
    printf 'payload\n' >"$root/common/app/.rc"
    cd "$work"

    run_envmaker() {
        with_test_home "$home" env XDG_CONFIG_HOME=xdg bash "$work/tool alias/envmaker.sh" "$@" </dev/null
    }

    for mode in legacy stack; do
        home="$work/$mode-home"
        mkdir -p "$home" xdg/envmaker
        config=xdg/envmaker/config
        key=dotfiles_dir
        [[ "$mode" != stack ]] || key=source.generic
        for action in stow restow; do
            printf '# comment\r\n\n  envmaker.checkout = /old\r\n%s=%s\nwriter.default_source=generic\n  envmaker.checkout=/duplicate\ndotfiles_release.checkout=/custom' \
                "$key" "$root" >"$config"
            cp "$config" before
            chmod 640 "$config"
            run_envmaker --yes --dry-run execstow "$action" >/dev/null
            cmp before "$config" || fail "$mode $action preview changed the registry"
            run_envmaker --yes execstow "$action" >/dev/null
            printf '# comment\r\n\n%s\r\n%s=%s\nwriter.default_source=generic\ndotfiles_release.checkout=/custom' \
                "$entry" "$key" "$root" >expected
            cmp expected "$config" || fail "$mode $action did not replace metadata in place"
            perl -e 'exit(((stat($ARGV[0]))[2] & 0777) != 0640)' "$config" ||
                fail "$mode $action changed the registry mode"
            [[ -L "$home/.rc" ]] || fail "$mode $action did not link the fixture"
        done

        printf '%s=%s\nenvmaker.checkout=/stale\n' "$key" "$root" >"$config"
        cp "$config" before
        run_envmaker listdirs >/dev/null
        run_envmaker ls >/dev/null
        run_envmaker --dry-run init "$work/new-$mode" >/dev/null
        run_envmaker recover inspect >/dev/null 2>&1 || [[ $? -eq 2 ]]
        run_envmaker --yes execstow delete >/dev/null
        cmp before "$config" || fail "$mode non-apply command rewrote the registry"

        if run_envmaker execstow stow >/dev/null 2>&1; then
            fail "$mode unconfirmed apply must fail"
        fi
        cmp before "$config" || fail "$mode failed apply rewrote the registry"
        ln -s "$work/unmanaged" "$home/.rc"
        if run_envmaker execstow restow >/dev/null 2>&1; then
            fail "$mode conflicting restow must fail"
        fi
        cmp before "$config" || fail "$mode conflicting restow rewrote the registry"
    done

    home="$work/migrate-home"
    mkdir -p "$home"
    printf '%s=%s\n' dotfiles_dir "$root" >"$config"
    run_envmaker --yes execstow stow >/dev/null
    printf 'source.generic=%s' "$root" >"$config"
    cp "$config" before
    run_envmaker --dry-run migrate --from generic >/dev/null
    cmp before "$config" || fail 'migration preview changed the registry'
    run_envmaker --yes migrate --from generic >/dev/null
    printf 'source.generic=%s\n%s\n' "$root" "$entry" >expected
    cmp expected "$config" || fail 'migration did not append metadata after the source'
)

test_checkout_registration_missing_and_symlinked_registry() (
    local work home root config output
    work=$(mktemp -d "$TMPDIR/case.XXXXXX")
    home="$work/home"
    root="$work/dotfiles"
    config="$home/.config/envmaker/config"
    mkdir -p "$root/common/app" "$root/parts" "$home"
    printf 'payload\n' >"$root/common/app/.rc"

    output=$(with_test_home "$home" bash "$ENVMAKER_SH" --dotfiles-dir "$root" execstow restow 2>&1)
    assert_contains "$output" 'checkout registration skipped because' 'missing registry must be reported'
    [[ ! -e "$config" && -L "$home/.rc" ]] || fail 'override apply must link without creating a registry'

    mkdir -p "${config%/*}"
    printf 'untouched\n' >"$work/registry"
    ln -s "$work/registry" "$config"
    output=$(with_test_home "$home" bash "$ENVMAKER_SH" --dotfiles-dir "$root" execstow restow 2>&1)
    assert_contains "$output" 'registry is a symlink' 'symlinked registry must be refused'
    [[ -L "$config" && -L "$home/.rc" ]] || fail 'registration refusal must preserve the symlink and apply'
    assert_file_content "$work/registry" untouched 'symlink target must stay untouched'
)

check_checkout_registration_preserves_edit() (
    local kind="$1"
    local work home root config output failed=0
    work=$(mktemp -d "$TMPDIR/case.XXXXXX")
    home="$work/home"
    root="$work/dotfiles"
    config="$home/.config/envmaker/config"
    mkdir -p "$root/common/app" "$root/parts" "${config%/*}"
    printf 'payload\n' >"$root/common/app/.rc"
    printf '# initial\nenvmaker.checkout=/initial\n' >"$config"
    printf '# changed\nenvmaker.checkout=/initial\n' >"$work/expected"
    if [[ $kind == replacement ]]; then
        cp "$work/expected" "$work/staged"
        ln "$work/staged" "$work/expected-inode"
    else
        ln "$config" "$work/expected-inode"
    fi

    cat >"$work/CheckoutEdit.pm" <<'PERL'
package CheckoutEdit;
use strict;
use warnings;
use Envmaker::TargetGuard ();
our @edit_stat;
BEGIN {
    if ($0 =~ m{(?:^|/)register_checkout\.pl\z} && $ENV{TEST_REGISTRY_EDIT} eq 'in-place') {
        # Keep the real device, inode, mode, owner, size and mtime. Present
        # the pre-edit ctime in both fresh observations to model unchanged
        # timestamp resolution without relying on the clock.
        *CORE::GLOBAL::lstat = sub (_) {
            my @entry = CORE::lstat($_[0]);
            keep_ctime(\@entry);
            return wantarray ? @entry : !!@entry;
        };
        *CORE::GLOBAL::stat = sub (_) {
            my @entry = CORE::stat($_[0]);
            keep_ctime(\@entry);
            return wantarray ? @entry : !!@entry;
        };
    }
}
sub keep_ctime {
    my ($entry) = @_;
    if (@edit_stat && @$entry && $entry->[0] == $edit_stat[0] && $entry->[1] == $edit_stat[1]) {
        $entry->[10] = $edit_stat[10];
    }
}
if ($0 =~ m{(?:^|/)register_checkout\.pl\z}) {
    no warnings 'redefine';
    my $snapshot_check = \&Envmaker::TargetGuard::require_file_snapshot;
    my $edited = 0;
    *Envmaker::TargetGuard::require_file_snapshot = sub {
        # Edit the registry immediately before the final snapshot check.
        if (!$edited++) {
            my ($config, $fixture) = @ENV{qw(TEST_REGISTRY TEST_REGISTRY_FIXTURE)};
            if ($ENV{TEST_REGISTRY_EDIT} eq 'replacement') {
                rename "$fixture/staged", $config or die "Replace $config: $!";
            } else {
                @edit_stat = CORE::stat($config) or die "Inspect $config: $!";
                open my $expected, '<', "$fixture/expected" or die "Read fixture: $!";
                my $bytes = do { local $/; <$expected> };
                length($bytes) == $edit_stat[7] or die "Fixture edit must preserve size";
                open my $output, '>', $config or die "Edit $config: $!";
                print {$output} $bytes or die "Write $config: $!";
                close $output or die "Close $config: $!";
                utime @edit_stat[8, 9], $config or die "Restore registry mtime: $!";
            }
        }
        return $snapshot_check->(@_);
    };
}
1;
PERL
    output=$(with_test_home "$home" env PERL5LIB="$work:$REPO_ROOT/bin" PERL5OPT=-MCheckoutEdit \
        TEST_REGISTRY="$config" TEST_REGISTRY_FIXTURE="$work" TEST_REGISTRY_EDIT="$kind" \
        bash "$ENVMAKER_SH" --dotfiles-dir "$root" execstow restow 2>&1)
    [[ "$config" -ef "$work/expected-inode" ]] ||
        { printf 'ASSERTION FAILED: %s registry inode must survive\n' "$kind"; failed=1; }
    cmp "$work/expected" "$config" ||
        { printf 'ASSERTION FAILED: %s registry bytes must survive\n' "$kind"; failed=1; }
    [[ "$home/.rc" -ef "$root/common/app/.rc" && -L "$home/.rc" ]] ||
        fail 'registration refusal must preserve successful apply'
    (assert_contains "$output" "registry changed before replacement: $config; reconcile before retrying" \
        "$kind registry refusal must identify the path and reconciliation") || failed=1

    output=$(with_test_home "$home" bash "$ENVMAKER_SH" --dotfiles-dir "$root" execstow restow 2>&1)
    assert_not_contains "$output" 'could not register its checkout' 'clean registration retry must succeed'
    printf '# changed\nenvmaker.checkout="%s"\n' "$REPO_ROOT" >"$work/expected-retry"
    cmp "$work/expected-retry" "$config" || fail 'retry must register the checkout and preserve the edit'
    return "$failed"
)

test_checkout_registration_preserves_replacement() {
    check_checkout_registration_preserves_edit replacement
}

test_checkout_registration_preserves_in_place_edit() {
    check_checkout_registration_preserves_edit in-place
}

check_checkout_registration_staging() {
    local work
    work=$(mktemp -d "$TMPDIR/case.XXXXXX")
    LC_ALL=C perl -I"$REPO_ROOT/tests" - "$REPO_ROOT/bin/register_checkout.pl" \
        "$REPO_ROOT/tests" "$work" "$@" <<'PERL'
use strict;
use warnings;
use Fcntl qw(S_IMODE);
use POSIX ();
use Test::More;

sub write_bytes {
    my ($path, $bytes) = @_;
    open my $fh, '>:raw', $path or die "$path: $!";
    print {$fh} $bytes or die "$path: $!";
    close $fh or die "$path: $!";
}

sub read_bytes {
    my ($path) = @_;
    open my $fh, '<:raw', $path or die "$path: $!";
    local $/;
    return <$fh> // '';
}

sub entries {
    my ($path) = @_;
    opendir my $dh, $path or die "$path: $!";
    return sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
}

my ($writer, $test_lib, $work, @cases) = @ARGV;
my %signals = (HUP => POSIX::SIGHUP(), INT => POSIX::SIGINT(), TERM => POSIX::SIGTERM());
my $entry = qq{envmaker.checkout="/checkout"\n};
for my $case (@cases) {
    subtest $case => sub {
        my $root = "$work/$case";
        my $registry = "$root/registry/config";
        my $tmp = "$root/tmp";
        for my $dir ($root, "$root/registry", $tmp) {
            mkdir $dir or die "$dir: $!";
        }
        my $sentinel = "$root/registry/.config.sentinel";
        write_bytes($sentinel, "unrelated staging name\n");
        write_bytes("$tmp/sentinel", "unrelated temporary file\n");
        my $before = $case eq 'current' ? $entry : $case eq 'empty' ? '' : "# retained\r\n";
        if ($case ne 'missing') {
            write_bytes($registry, $before);
            chmod 0640, $registry or die "Set registry mode: $!";
            link $registry, "$root/original" or die "Record registry inode: $!";
        }
        if ($case eq 'replace-stage') {
            write_bytes("$root/replacement", "replacement staging inode\n");
            link "$root/replacement", "$root/replacement-inode" or die "Record replacement inode: $!";
        }

        my $pid = fork();
        defined $pid or die "fork: $!";
        if (!$pid) {
            $ENV{TMPDIR} = $tmp;
            $ENV{STAGING_DESTINATION} = 'config';
            $ENV{STAGING_REPLACEMENT} = "$root/replacement";
            # A write fault also detects unexpected staging on a no-op.
            $ENV{STAGING_FAULT} = $case =~ /\A(?:missing|current)\z/ ? 'write' : $case;
            @SIG{keys %signals} = ('DEFAULT') x keys %signals;
            $SIG{TERM} = 'IGNORE' if $case eq 'ignore';
            open STDERR, '>', "$root/stderr" or die "Capture registry diagnostics: $!";
            my @command = ($^X, "-I$test_lib", '-MStagingFault');
            if ($case eq 'handler') {
                push @command, '-e', '
                    $SIG{TERM} = sub { print STDERR "Caller handled $_[0]\n" };
                    my $writer = shift @ARGV;
                    do $writer;
                    die $@ if $@;
                ';
            }
            exec @command, $writer, $registry, '/checkout' or die "exec: $!";
        }
        waitpid($pid, 0) == $pid or die "waitpid: $!";
        my $wait = $?;
        my $warning = "Warning: envmaker could not register its checkout in $registry: ";
        my $boundary = "Signal at staged rename\n";
        my $success = $case =~ /\A(?:handler|ignore|empty)\z/;
        if (exists $signals{$case}) {
            is($wait, $signals{$case}, 'raw wait status reports the original signal');
            is(read_bytes("$root/stderr"), $boundary, 'signal delivered before rename');
        } elsif ($case =~ /\A(?:write|rename|replace-stage)\z/) {
            my $message = $case eq 'write' ? 'cannot write temporary registry' : 'cannot replace registry';
            is($wait, 1 << 8, 'exit status is 1');
            is(read_bytes("$root/stderr"), "$warning$message: Input/output error\n", 'original warning');
        } else {
            is($wait, 0, 'exit status is 0');
            my %diagnostics = (
                missing => "envmaker: checkout registration skipped because $registry does not exist.\n",
                handler => $boundary . "Caller handled TERM\n",
                ignore => $boundary,
            );
            is(read_bytes("$root/stderr"), $diagnostics{$case} // '', 'expected diagnostic');
        }

        my @expected_names = ('.config.sentinel');
        if ($case eq 'missing') {
            ok(!-e $registry, 'registry stays absent');
        } else {
            push @expected_names, 'config';
            is(read_bytes($registry), $success ? $before . $entry : $before, 'registry bytes');
            is(S_IMODE((stat $registry)[2]), 0640, 'registry mode');
        }
        if ($case eq 'current') {
            my @original = stat "$root/original";
            my @current = stat $registry;
            is_deeply([@current[0, 1]], [@original[0, 1]], 'current registry keeps its inode');
        }
        if ($case eq 'replace-stage') {
            my ($replacement) = grep { /^\.config\./ && $_ ne '.config.sentinel' } entries("$root/registry");
            ok(defined $replacement, 'staging replacement survives cleanup');
            if (defined $replacement) {
                my @expected = stat "$root/replacement-inode";
                my @found = lstat "$root/registry/$replacement";
                is_deeply([@found[0, 1]], [@expected[0, 1]], 'replacement keeps its inode');
                is(read_bytes("$root/registry/$replacement"), "replacement staging inode\n", 'replacement bytes');
                push @expected_names, $replacement;
            }
        }
        is_deeply([entries("$root/registry")], [sort @expected_names], 'no staging residue in registry directory');
        is_deeply([entries($tmp)], ['sentinel'], 'no staging residue in TMPDIR');
        is(read_bytes($sentinel), "unrelated staging name\n", 'same-prefix sentinel unchanged');
        is(read_bytes("$tmp/sentinel"), "unrelated temporary file\n", 'TMPDIR sentinel unchanged');
    };
}
done_testing;
PERL
}

test_checkout_registration_cleans_staging_on_signals() {
    check_checkout_registration_staging HUP INT TERM
}

test_checkout_registration_cleans_staging_on_io_errors() {
    check_checkout_registration_staging write rename
}

test_checkout_registration_preserves_staging_replacement() {
    check_checkout_registration_staging replace-stage
}

test_checkout_registration_preserves_dispositions_and_registry_cases() {
    check_checkout_registration_staging handler ignore missing current empty
}

test_del_non_interactive_without_and_with_yes() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local target_link
    local run_tmpdir
    local status
    local output
    local summary_count

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"

    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    run_tmpdir="${tmpdir}/run-tmp"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common" "$test_home" "$run_tmpdir"
    printf 'keep\n' > "${run_tmpdir}/sentinel.txt"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    # Create a managed symlink pointing into dotfiles_dir
    target_link="${test_home}/.testrc"
    ln -s "${dotfiles_dir}/common/.testrc" "$target_link"

    # Without --yes, del must fail on non-TTY
    status=0
    output="$(
        TMPDIR="$run_tmpdir" HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" del </dev/null 2>&1
    )" || status=$?
    [[ $status -eq 1 ]] || fail "non-interactive del without --yes should exit 1 (got $status)"
    assert_contains \
        "$output" \
        "envmaker.sh: confirmation required but stdin is not a TTY; pass --yes to continue" \
        "del without --yes should abort with TTY error"
    [[ -L "$target_link" ]] || {
        echo "ASSERTION FAILED: failed del must not delete symlinks"
        exit 1
    }
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "non-interactive del refusal without --yes"

    # With --yes, del must proceed and remove the symlink
    output="$(
        TMPDIR="$run_tmpdir" HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --yes del </dev/null
    )"
    assert_contains "$output" "Links to remove:" "del should list links to remove"
    summary_count=$(grep -Fxc 'Removed 1 managed link(s).' <<< "$output") ||
        fail "del must print a removal summary"
    [[ "$summary_count" -eq 1 ]] || fail "del must print the removal summary exactly once (got $summary_count)"
    [[ ! -e "$target_link" && ! -L "$target_link" ]] || {
        echo "ASSERTION FAILED: successful del should remove the symlink"
        exit 1
    }
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "successful del"
}

# Runs a command with HOME and every XDG directory inside the given test home.
with_test_home() {
    local test_home="$1"
    shift
    HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb "$@"
}

# Single-repository completion fixture: a configured dotfiles tree with an
# application part for `printf`, which discovery always selects because the
# command exists in every shell. Sets completion_* variables for the caller.
setup_completion_fixture() {
    local tmpdir="$1"

    completion_home="${tmpdir}/home"
    completion_dotfiles="${tmpdir}/dotfiles"
    completion_source="${completion_dotfiles}/parts/application/printf/completions/.shellinclude/completions_printf.sh"
    completion_input="${tmpdir}/completion-input"
    mkdir -p "${completion_dotfiles}/parts/application" "${completion_dotfiles}/common" "$completion_home"
    write_dotfiles_config "$completion_home" "$completion_dotfiles"
    printf '#compdef printf\n_complete_printf() { :; }\n' > "$completion_input"
}

# Stows common/ownerpkg with real Stow, folding $HOME/.shellinclude into it.
seed_shellinclude_fold() {
    local test_home="$1"
    local dotfiles_dir="$2"
    local stow_bin="/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow"

    mkdir -p "${dotfiles_dir}/common/ownerpkg/.shellinclude"
    printf 'owner\n' > "${dotfiles_dir}/common/ownerpkg/.shellinclude/owner.sh"
    (cd "${dotfiles_dir}/common" && with_test_home "$test_home" "$stow_bin" --target="$test_home" --stow ownerpkg)
    [[ -L "${test_home}/.shellinclude" ]] || fail "precondition setup must fold .shellinclude into common/ownerpkg"
}

assert_no_unfold_leftovers() {
    local test_home="$1"
    local leftover

    for leftover in "$test_home"/.shellinclude.dft-unfold.*; do
        [[ ! -e "$leftover" && ! -L "$leftover" ]] || fail "a replacement directory was left behind: $leftover"
    done
}

test_completion_import_keeps_shellinclude_real_in_fresh_home() {
    local tmpdir
    local output
    local owner_file

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    setup_completion_fixture "$tmpdir"

    output="$(with_test_home "$completion_home" bash "$ADD_COMPLETION_SH" printf < "$completion_input" 2>&1)" \
        || fail "a fresh-home completion import must succeed (output: ${output})"
    cmp -s "$completion_input" "$completion_source" || fail "the completion source must hold the exact input"
    [[ -d "${completion_home}/.shellinclude" && ! -L "${completion_home}/.shellinclude" ]] \
        || fail "the import must create ~/.shellinclude as a real directory, not fold it"
    [[ -L "${completion_home}/.shellinclude/completions_printf.sh" ]] || fail "the import must link the completion file itself"
    [[ "${completion_home}/.shellinclude/completions_printf.sh" -ef "$completion_source" ]] \
        || fail "the completion link must resolve to the saved completion"

    # Another package that ships .shellinclude files must restow cleanly next to it.
    owner_file="${completion_dotfiles}/common/ownerpkg/.shellinclude/owner.sh"
    mkdir -p "$(dirname "$owner_file")"
    printf 'owner\n' > "$owner_file"
    output="$(with_test_home "$completion_home" bash "$ENVMAKER_SH" --yes execstow restow </dev/null 2>&1)" \
        || fail "a following execstow restow must succeed (output: ${output})"
    assert_not_contains "$output" "not owned by stow" "the restow must not hit a folded .shellinclude"
    [[ -d "${completion_home}/.shellinclude" && ! -L "${completion_home}/.shellinclude" ]] \
        || fail "The home .shellinclude must stay a real directory after restow"
    [[ "${completion_home}/.shellinclude/completions_printf.sh" -ef "$completion_source" ]] \
        || fail "the completion must stay linked after restow"
    [[ "${completion_home}/.shellinclude/owner.sh" -ef "$owner_file" ]] \
        || fail "the other package's file must be linked after restow"
}

test_completion_import_unfolds_fold_owned_by_another_package() {
    local tmpdir
    local output
    local owner_dir
    local owner_entries

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    setup_completion_fixture "$tmpdir"
    seed_shellinclude_fold "$completion_home" "$completion_dotfiles"
    owner_dir="${completion_dotfiles}/common/ownerpkg/.shellinclude"

    output="$(with_test_home "$completion_home" bash "$ADD_COMPLETION_SH" printf < "$completion_input" 2>&1)" \
        || fail "the import must unfold a fold owned by another package (output: ${output})"
    assert_contains "$output" "Unfolding directory symlink ${completion_home}/.shellinclude" "the import must report the unfold"
    assert_not_contains "$output" "not owned by stow" "the import must not hit the Stow conflict"
    [[ -d "${completion_home}/.shellinclude" && ! -L "${completion_home}/.shellinclude" ]] \
        || fail "The home .shellinclude must become a real directory"
    [[ "${completion_home}/.shellinclude/owner.sh" -ef "${owner_dir}/owner.sh" ]] || fail "the owner's file must stay linked"
    [[ "$(readlink "${completion_home}/.shellinclude/owner.sh")" != /* ]] || fail "unfolded entries must use relative links like Stow"
    [[ "${completion_home}/.shellinclude/completions_printf.sh" -ef "$completion_source" ]] || fail "the completion must be linked"
    owner_entries="$(cd "$owner_dir" && find . -mindepth 1 -print)"
    [[ "$owner_entries" == "./owner.sh" && "$(<"${owner_dir}/owner.sh")" == "owner" ]] \
        || fail "the owner's source directory must keep exactly its own contents (found: ${owner_entries})"
    assert_no_unfold_leftovers "$completion_home"

    output="$(with_test_home "$completion_home" bash "$ENVMAKER_SH" --yes execstow restow </dev/null 2>&1)" \
        || fail "a following execstow restow must succeed (output: ${output})"
    assert_not_contains "$output" "Unfolding" "nothing is left to unfold after the import"
    [[ "${completion_home}/.shellinclude/owner.sh" -ef "${owner_dir}/owner.sh" ]] || fail "the owner's file must stay linked after restow"
    [[ "${completion_home}/.shellinclude/completions_printf.sh" -ef "$completion_source" ]] || fail "the completion must stay linked after restow"
}

test_completion_import_refuses_external_directory_symlink() {
    local tmpdir
    local output
    local external_dir
    local external_entries

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    setup_completion_fixture "$tmpdir"
    external_dir="${tmpdir}/external-shellinclude"
    mkdir -p "$external_dir"
    printf 'external\n' > "${external_dir}/external.sh"
    ln -s "$external_dir" "${completion_home}/.shellinclude"

    if output="$(with_test_home "$completion_home" bash "$ADD_COMPLETION_SH" printf < "$completion_input" 2>&1)"; then
        fail "the import must refuse a directory symlink that points outside the repository"
    fi
    assert_contains "$output" "GNU Stow could not link it" "the refusal must come from Stow, not from a replacement"
    assert_not_contains "$output" "Unfolding" "an external directory symlink must never be unfolded"
    [[ -L "${completion_home}/.shellinclude" && "$(readlink "${completion_home}/.shellinclude")" == "$external_dir" ]] \
        || fail "the external directory symlink must survive the refusal"
    external_entries="$(cd "$external_dir" && find . -mindepth 1 -print)"
    [[ "$external_entries" == "./external.sh" ]] || fail "the external directory must keep its contents (found: ${external_entries})"
    cmp -s "$completion_input" "$completion_source" || fail "the completion must stay saved after the refusal"
    assert_no_unfold_leftovers "$completion_home"
}

test_completion_import_refuses_regular_file_conflict() {
    local tmpdir
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    setup_completion_fixture "$tmpdir"

    # A regular file where the completion link belongs.
    mkdir -p "${completion_home}/.shellinclude"
    printf 'human completion\n' > "${completion_home}/.shellinclude/completions_printf.sh"
    if output="$(with_test_home "$completion_home" bash "$ADD_COMPLETION_SH" printf < "$completion_input" 2>&1)"; then
        fail "the import must refuse a regular file at the completion link"
    fi
    assert_contains "$output" "GNU Stow could not link it" "the conflicting file must be refused by Stow"
    [[ -f "${completion_home}/.shellinclude/completions_printf.sh" && ! -L "${completion_home}/.shellinclude/completions_printf.sh" ]] \
        || fail "the regular file must not be replaced"
    [[ "$(<"${completion_home}/.shellinclude/completions_printf.sh")" == "human completion" ]] \
        || fail "the regular file must keep its contents"
    [[ ! -e "${completion_home}/.shellinclude/completions_printf.sh.orig" ]] || fail "the import must not back up the file"

    # A regular file where the .shellinclude directory belongs.
    rm "${completion_home}/.shellinclude/completions_printf.sh"
    rmdir "${completion_home}/.shellinclude"
    printf 'not a directory\n' > "${completion_home}/.shellinclude"
    if output="$(with_test_home "$completion_home" bash "$ADD_COMPLETION_SH" printf < "$completion_input" 2>&1)"; then
        fail "the import must refuse a regular file at ~/.shellinclude"
    fi
    assert_contains "$output" "GNU Stow could not link it" "the conflicting file must be refused by Stow"
    [[ -f "${completion_home}/.shellinclude" && "$(<"${completion_home}/.shellinclude")" == "not a directory" ]] \
        || fail "The home .shellinclude must keep its regular-file contents"
    cmp -s "$completion_input" "$completion_source" || fail "the completion must stay saved after the refusal"
}

test_completion_import_stops_before_stow_on_inspection_failure() {
    local tmpdir
    local output
    local status
    local fake_stow
    local stow_log
    local owner_dir

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    setup_completion_fixture "$tmpdir"
    seed_shellinclude_fold "$completion_home" "$completion_dotfiles"
    owner_dir="${completion_dotfiles}/common/ownerpkg/.shellinclude"
    fake_stow="${tmpdir}/fake-stow"
    stow_log="${tmpdir}/stow.log"
    printf '#!/usr/bin/env bash\nprintf "called\\n" >> "%s"\n' "$stow_log" > "$fake_stow"
    chmod +x "$fake_stow"

    # The folded link cannot be resolved without search permission.
    chmod 000 "$owner_dir"
    status=0
    output="$(with_test_home "$completion_home" env ENVMAKER_STOW_EXEC="$fake_stow" bash "$ADD_COMPLETION_SH" printf < "$completion_input" 2>&1)" || status=$?
    chmod 755 "$owner_dir"

    [[ $status -ne 0 ]] || fail "the import must fail when a folded link cannot be inspected"
    assert_contains "$output" "GNU Stow did not run" "the failure must say that Stow did not run"
    [[ ! -e "$stow_log" ]] || fail "Stow must not run after an inspection failure"
    [[ -L "${completion_home}/.shellinclude" ]] || fail "the folded link must stay in place"
    assert_no_unfold_leftovers "$completion_home"
}

test_completion_import_cleans_up_when_preparation_is_interrupted() {
    local tmpdir run_tmpdir shim_dir output result

    tmpdir=$(mktemp -d "$TMPDIR/case.XXXXXX")
    setup_completion_fixture "$tmpdir"
    run_tmpdir="$tmpdir/run-tmp"
    shim_dir="$tmpdir/perl"
    mkdir -p "$run_tmpdir" "$shim_dir"
    printf 'keep\n' > "$run_tmpdir/sentinel.txt"
    cat > "$shim_dir/InterruptPrepare.pm" <<'EOF'
package InterruptPrepare;
use strict;
use warnings;

if ($0 =~ m{/stow_prepare\.pl\z}) {
    while (@ARGV > 1) {
        if ($ARGV[0] eq '--report' && -f $ARGV[1]) {
            warn "interrupting active preparation\n";
            kill('TERM', getppid()) or die "failed to signal completion importer: $!";
            exit 0;
        }
        shift @ARGV;
    }
    die "missing preparation report";
}
1;
EOF

    result=0
    output=$(with_test_home "$completion_home" env TMPDIR="$run_tmpdir" \
        PERL5LIB="$shim_dir" PERL5OPT=-MInterruptPrepare ENVMAKER_STOW_EXEC=/bin/false \
        bash "$ADD_COMPLETION_SH" printf < "$completion_input" 2>&1) || result=$?
    [[ "$result" == 143 ]] || fail "interrupted completion import returned $result (output: $output)"
    assert_contains "$output" "interrupting active preparation" "the signal must arrive with the preparation report present"
    assert_contains "$output" "Saved Zsh completion: $completion_source" "the save diagnostic must survive interruption"
    cmp -s "$completion_input" "$completion_source" || fail "interruption must keep the saved completion"
    [[ "$(<"$run_tmpdir/sentinel.txt")" == keep ]] || fail "interruption must keep the unrelated sentinel"
    assert_tmpdir_only_sentinel "$run_tmpdir" sentinel.txt "interrupted completion import"
}

test_restow_stops_before_stow_on_inspection_failure() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local owner_dir
    local other_file
    local run_tmpdir
    local sentinel_content
    local output
    local status
    local stow_bin

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    run_tmpdir="${tmpdir}/run-tmp"
    owner_dir="${dotfiles_dir}/common/ownerpkg/.config/environment.d"
    other_file="${dotfiles_dir}/parts/role/otherpkg/.config/environment.d/89-other.conf"
    stow_bin="/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow"
    mkdir -p "$owner_dir" "$(dirname "$other_file")" "${dotfiles_dir}/rules" "${test_home}/.config" "$run_tmpdir"
    printf 'keep\n' > "${run_tmpdir}/sentinel.txt"
    printf 'owner\n' > "${owner_dir}/90-owner.conf"
    printf 'other\n' > "$other_file"
    printf '#!/usr/bin/env bash\nexit 0\n' > "${dotfiles_dir}/rules/role"
    chmod +x "${dotfiles_dir}/rules/role"
    write_dotfiles_config "$test_home" "$dotfiles_dir"
    (cd "${dotfiles_dir}/common" && with_test_home "$test_home" "$stow_bin" --target="$test_home" --stow ownerpkg)
    [[ -L "${test_home}/.config/environment.d" ]] || fail "precondition setup must fold .config/environment.d into the common part"

    chmod 000 "$owner_dir"
    status=0
    output="$(with_test_home "$test_home" env TMPDIR="$run_tmpdir" bash "$ENVMAKER_SH" --yes execstow restow </dev/null 2>&1)" || status=$?
    chmod 755 "$owner_dir"

    [[ $status -eq 1 ]] || fail "restow must exit 1 when a folded link cannot be inspected (got $status)"
    assert_contains "$output" "Stopped before Stow" "restow must stop before Stow"
    [[ -L "${test_home}/.config/environment.d" ]] || fail "the folded link must stay in place"
    [[ ! -e "${owner_dir}/89-other.conf" && ! -L "${owner_dir}/89-other.conf" ]] \
        || fail "Stow must not link into the owner's source directory"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "restow inspection failure"
    sentinel_content="$(<"${run_tmpdir}/sentinel.txt")"
    [[ "$sentinel_content" == "keep" ]] || fail "unrelated sentinel content must stay unchanged"
}

test_restow_cleans_up_temp_files_when_stow_fails() {
    local tmpdir
    local test_home
    local real_fail_home
    local real_fail_dotfiles
    local clean_home
    local dotfiles_dir
    local run_tmpdir
    local negative_tmpdir
    local sentinel_content
    local output
    local neg_output
    local status
    local neg_status

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    clean_home="${tmpdir}/clean-home"
    dotfiles_dir="${tmpdir}/dotfiles"
    run_tmpdir="${tmpdir}/run-tmp"
    negative_tmpdir="${tmpdir}/negative-tmp"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg" "$test_home" "$clean_home" "$run_tmpdir" "$negative_tmpdir"
    printf 'managed\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    printf 'external\n' > "${tmpdir}/external_target"
    ln -s "${tmpdir}/external_target" "${test_home}/.testrc"
    printf 'keep\n' > "${run_tmpdir}/sentinel.txt"
    write_dotfiles_config "$test_home" "$dotfiles_dir"
    write_dotfiles_config "$clean_home" "$dotfiles_dir"

    status=0
    output="$(
        with_test_home "$test_home" env TMPDIR="$run_tmpdir" bash "$ENVMAKER_SH" --yes execstow restow </dev/null 2>&1
    )" || status=$?

    [[ $status -ne 0 ]] || fail "real restow must fail when Stow encounters a conflicting external symlink"
    assert_contains "$output" "existing target is not owned by stow" "Stow conflict diagnostic must be preserved"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "failing real Stow during restow"
    sentinel_content="$(<"${run_tmpdir}/sentinel.txt")"
    [[ "$sentinel_content" == "keep" ]] || fail "unrelated sentinel content must stay unchanged"

    # Real Stow failure after the conflict check passes: a read-only target
    # directory makes GNU Stow fail during link creation after snapshots start.
    real_fail_home="${tmpdir}/real-fail-home"
    real_fail_dotfiles="${tmpdir}/real-fail-dotfiles"
    mkdir -p "${real_fail_dotfiles}/parts" "${real_fail_dotfiles}/common/basepkg/locked" "${real_fail_home}/locked"
    printf 'managed\n' > "${real_fail_dotfiles}/common/basepkg/locked/item"
    write_dotfiles_config "$real_fail_home" "$real_fail_dotfiles"
    chmod 555 "${real_fail_home}/locked"
    status=0
    output="$(
        with_test_home "$real_fail_home" env TMPDIR="$run_tmpdir" bash "$ENVMAKER_SH" --yes execstow restow </dev/null 2>&1
    )" || status=$?
    chmod 755 "${real_fail_home}/locked"

    [[ $status -ne 0 ]] || fail "real restow must fail when Stow cannot write into a read-only target directory"
    assert_contains "$output" "Stow failed in ${real_fail_dotfiles}/common" "real Stow failure diagnostic must be preserved"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "failing real Stow call during restow"
    sentinel_content="$(<"${run_tmpdir}/sentinel.txt")"
    [[ "$sentinel_content" == "keep" ]] || fail "unrelated sentinel content must stay unchanged"

    # Negative control 1: the TMPDIR leftover check must fail when a tmp.* file remains.
    printf 'keep\n' > "${negative_tmpdir}/sentinel.txt"
    printf 'leaked\n' > "${negative_tmpdir}/tmp.leaked"
    neg_status=0
    neg_output="$(
        (assert_tmpdir_only_sentinel "$negative_tmpdir" "sentinel.txt" "negative control") 2>&1
    )" || neg_status=$?
    [[ $neg_status -ne 0 ]] || fail "negative control: assert_tmpdir_only_sentinel must fail when a tmp.* file remains"
    assert_contains "$neg_output" "tmp.leaked" "negative control must report the leaked tmp.* file"

    # Negative control 2: without the conflicting symlink, the same restow succeeds and leaves only the sentinel.
    output="$(
        with_test_home "$clean_home" env TMPDIR="$run_tmpdir" bash "$ENVMAKER_SH" --yes execstow restow </dev/null 2>&1
    )"
    [[ -L "${clean_home}/.testrc" ]] || fail "clean restow control must link .testrc"
    assert_contains "$output" "Linked" "clean restow control must report the new link"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "successful restow control"
}

test_restow_cleans_up_first_snapshot_when_second_allocation_fails() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local run_tmpdir
    local fake_bin
    local real_mktemp
    local mktemp_log
    local first_snapshot_record
    local first_snapshot_path
    local sentinel_content
    local status
    local output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    run_tmpdir="${tmpdir}/run-tmp"
    fake_bin="${tmpdir}/fake-bin"
    mktemp_log="${tmpdir}/mktemp.log"
    first_snapshot_record="${tmpdir}/first_snapshot.path"
    real_mktemp="$(command -v mktemp)"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg" "$test_home" "$run_tmpdir" "$fake_bin"
    printf 'managed\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    printf 'keep\n' > "${run_tmpdir}/sentinel.txt"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    cat > "${fake_bin}/mktemp" <<EOF
#!/usr/bin/env bash
set -euo pipefail
real_mktemp=$(printf '%q' "$real_mktemp")
mktemp_log=$(printf '%q' "$mktemp_log")
first_snapshot_record=$(printf '%q' "$first_snapshot_record")
target_marker=$(printf '%q' "${test_home}/.testrc")

if [[ -f "\$mktemp_log" ]]; then
    while IFS= read -r existing_path; do
        if [[ -n "\$existing_path" && -f "\$existing_path" ]] && grep -Fq -- "\$target_marker" "\$existing_path"; then
            printf '%s\n' "\$existing_path" > "\$first_snapshot_record"
            printf 'mktemp: injected second snapshot allocation failure\n' >&2
            exit 42
        fi
    done < "\$mktemp_log"
fi

created="\$("\$real_mktemp" "\$@")"
printf '%s\n' "\$created" >> "\$mktemp_log"
printf '%s\n' "\$created"
EOF
    chmod +x "${fake_bin}/mktemp"

    status=0
    output="$(
        with_test_home "$test_home" env TMPDIR="$run_tmpdir" PATH="${fake_bin}:${PATH}" \
            bash "$ENVMAKER_SH" --yes execstow restow </dev/null 2>&1
    )" || status=$?

    [[ $status -eq 42 ]] || fail "injected second snapshot failure must preserve exit status 42 (got $status)"
    assert_contains "$output" "mktemp: injected second snapshot allocation failure" "injected mktemp diagnostic must be preserved"
    [[ -f "$first_snapshot_record" ]] || fail "test shim must observe the live first snapshot before failing the second allocation"
    first_snapshot_path="$(<"$first_snapshot_record")"
    [[ -n "$first_snapshot_path" && ! -e "$first_snapshot_path" ]] \
        || fail "first snapshot file must be removed when second snapshot allocation fails: $first_snapshot_path"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "injected second snapshot allocation failure"
    sentinel_content="$(<"${run_tmpdir}/sentinel.txt")"
    [[ "$sentinel_content" == "keep" ]] || fail "unrelated sentinel content must stay unchanged"
}

test_create_temp_file_registers_path_on_sigterm() {
    local tmpdir run_tmpdir helper_source status=0

    tmpdir=$(mktemp -d "$TMPDIR/case.XXXXXX")
    run_tmpdir="$tmpdir/run tmp"
    helper_source="$tmpdir/temp_helpers.sh"
    mkdir -p "$run_tmpdir"
    printf 'keep\n' > "$tmpdir/expected"
    cp "$tmpdir/expected" "$run_tmpdir/sentinel.txt"
    sed '/^usage() {$/,$d' "$ENVMAKER_SH" > "$helper_source"

    TMPDIR="$run_tmpdir" bash -s -- "$helper_source" > "$tmpdir/stdout" <<'BASH' || status=$?
source "$1"
trap '
    if [[ ${FUNCNAME[0]:-} == create_temp_file && $BASH_COMMAND == "ENVMAKER_TEMP_FILES+="* ]]; then
        trap - DEBUG
        [[ -f "$tmp_file" ]] || exit 98
        kill -TERM "$$"
    fi
' DEBUG
create_temp_file allocated
exit 99
BASH
    [[ $status -eq 143 ]] || fail "SIGTERM before temp registration must exit 143 (got $status)"
    [[ ! -s "$tmpdir/stdout" ]] || fail "SIGTERM during temp registration must leave stdout empty"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "SIGTERM before temp registration"
    cmp -s "$tmpdir/expected" "$run_tmpdir/sentinel.txt" || fail "unrelated sentinel content must stay unchanged"
}

test_create_temp_file_survives_signal_to_allocator() {
    local tmpdir run_tmpdir helper_source real_mktemp signal expected_status status

    tmpdir=$(mktemp -d "$TMPDIR/case.XXXXXX")
    run_tmpdir="$tmpdir/run tmp"
    helper_source="$tmpdir/temp_helpers.sh"
    real_mktemp=$(command -v mktemp)
    mkdir -p "$run_tmpdir" "$tmpdir/bin"
    printf 'keep\n' > "$tmpdir/expected"
    cp "$tmpdir/expected" "$run_tmpdir/sentinel.txt"
    sed '/^usage() {$/,$d' "$ENVMAKER_SH" > "$helper_source"

    cat > "$tmpdir/bin/mktemp" <<'BASH'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf 'Usage: mktemp [args...] (test allocator shim)\n'
    exit 0
fi
created=$("$REAL_MKTEMP" "$@")
# Deliver both signals at the same checkpoint, while the probe is still
# waiting for the pathname. Both PIDs belong to this probe invocation.
kill -s "$PROBE_SIGNAL" "$PROBE_PID" "$$"
printf '%s\n' "$created"
BASH
    chmod +x "$tmpdir/bin/mktemp"

    for signal in HUP INT TERM; do
        case "$signal" in
            HUP) expected_status=129 ;;
            INT) expected_status=130 ;;
            TERM) expected_status=143 ;;
        esac

        status=0
        TMPDIR="$run_tmpdir" PATH="$tmpdir/bin:$PATH" REAL_MKTEMP="$real_mktemp" PROBE_SIGNAL="$signal" \
            bash -s -- "$helper_source" > "$tmpdir/stdout" <<'BASH' || status=$?
source "$1"
export PROBE_PID=$$
create_temp_file allocated
exit 99
BASH
        [[ $status -eq $expected_status ]] || fail "$signal to probe and allocator must exit $expected_status (got $status)"
        [[ ! -s "$tmpdir/stdout" ]] || fail "$signal during temp allocation must leave stdout empty"
        assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "$signal during temp allocation"
        cmp -s "$tmpdir/expected" "$run_tmpdir/sentinel.txt" || fail "unrelated sentinel content must stay unchanged"
    done
}

test_release_temp_file_preserves_registry_on_sigterm() {
    local tmpdir
    local run_tmpdir
    local helper_source
    local stdout_file
    local status=0
    local sentinel_content

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    run_tmpdir="$tmpdir/run tmp"
    helper_source="$tmpdir/temp_helpers.sh"
    stdout_file="$tmpdir/stdout"
    mkdir -p "$run_tmpdir"
    printf 'keep\n' > "$run_tmpdir/sentinel.txt"
    sed '/^usage() {$/,$d' "$ENVMAKER_SH" > "$helper_source"

    TMPDIR="$run_tmpdir" bash -s -- "$helper_source" > "$stdout_file" <<'BASH' || status=$?
source "$1"
create_temp_file first
create_temp_file second
release_temp_file "$first"
[[ ! -e "$first" && -f "$second" ]]
[[ ${#ENVMAKER_TEMP_FILES[@]} -eq 1 && ${ENVMAKER_TEMP_FILES[0]} == "$second" ]]
release_temp_file "$second"
[[ ! -e "$second" && ${#ENVMAKER_TEMP_FILES[@]} -eq 0 ]]
BASH
    [[ $status -eq 0 ]] || fail "normal release must remove each file and update the registry (got $status)"
    [[ ! -s "$stdout_file" ]] || fail "normal release must leave stdout empty"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "normal release"

    TMPDIR="$run_tmpdir" bash -s -- "$helper_source" > "$stdout_file" <<'BASH' || status=$?
source "$1"
create_temp_file first
create_temp_file second
trap '
    if [[ ${FUNCNAME[0]:-} == release_temp_file && $BASH_COMMAND == "((\${#remaining[@]} > 0))" ]]; then
        trap - DEBUG
        kill -TERM "$$"
    fi
' DEBUG
release_temp_file "$first"
exit 99
BASH
    [[ $status -eq 143 ]] || fail "SIGTERM inside release_temp_file must exit 143 (got $status)"
    [[ ! -s "$stdout_file" ]] || fail "SIGTERM cleanup must leave stdout empty"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "SIGTERM during release"
    sentinel_content="$(<"$run_tmpdir/sentinel.txt")"
    [[ "$sentinel_content" == keep ]] || fail "unrelated sentinel content must stay unchanged"
}

test_restow_cleans_up_temp_files_on_sigterm() {
    local tmpdir
    local test_home
    local dotfiles_dir
    local run_tmpdir
    local fake_bin
    local real_mktemp
    local mktemp_log
    local first_snapshot_record
    local first_snapshot_path
    local sentinel_content
    local ready_fifo
    local release_fifo
    local ready_line
    local child_pid
    local status
    local sig_output

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    run_tmpdir="${tmpdir}/run-tmp"
    fake_bin="${tmpdir}/fake-bin"
    mktemp_log="${tmpdir}/mktemp.log"
    first_snapshot_record="${tmpdir}/first_snapshot.path"
    ready_fifo="${tmpdir}/ready.fifo"
    release_fifo="${tmpdir}/release.fifo"
    real_mktemp="$(command -v mktemp)"
    mkdir -p "${dotfiles_dir}/parts" "${dotfiles_dir}/common/basepkg" "$test_home" "$run_tmpdir" "$fake_bin"
    mkfifo "$ready_fifo" "$release_fifo"
    printf 'managed\n' > "${dotfiles_dir}/common/basepkg/.testrc"
    printf 'keep\n' > "${run_tmpdir}/sentinel.txt"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    cat > "${fake_bin}/mktemp" <<EOF
#!/usr/bin/env bash
set -euo pipefail
real_mktemp=$(printf '%q' "$real_mktemp")
mktemp_log=$(printf '%q' "$mktemp_log")
first_snapshot_record=$(printf '%q' "$first_snapshot_record")
release_fifo=$(printf '%q' "$release_fifo")
target_marker=$(printf '%q' "${test_home}/.testrc")

if [[ -f "\$mktemp_log" ]]; then
    while IFS= read -r existing_path; do
        if [[ -n "\$existing_path" && -f "\$existing_path" ]] && grep -Fq -- "\$target_marker" "\$existing_path"; then
            printf '%s\n' "\$existing_path" > "\$first_snapshot_record"
            printf 'ready\n' >&3
            IFS= read -r _ < "\$release_fifo" || true
            exit 1
        fi
    done < "\$mktemp_log"
fi

created="\$("\$real_mktemp" "\$@")"
printf '%s\n' "\$created" >> "\$mktemp_log"
printf '%s\n' "\$created"
EOF
    chmod +x "${fake_bin}/mktemp"

    HOME="$test_home" \
    XDG_CONFIG_HOME="$test_home/.config" \
    XDG_STATE_HOME="$test_home/.local/state" \
    XDG_DATA_HOME="$test_home/.local/share" \
    XDG_CACHE_HOME="$test_home/.cache" \
    TERM=dumb \
    TMPDIR="$run_tmpdir" \
    PATH="${fake_bin}:${PATH}" \
        bash "$ENVMAKER_SH" --yes execstow restow </dev/null >"${tmpdir}/sig.out" 2>&1 3>"$ready_fifo" &
    child_pid=$!

    ready_line=""
    IFS= read -r ready_line < "$ready_fifo" || true
    if [[ "$ready_line" != "ready" ]]; then
        wait "$child_pid" || true
        fail "envmaker.sh did not reach the snapshot handshake before exiting"
    fi

    kill -TERM "$child_pid"
    printf 'go\n' > "$release_fifo"

    status=0
    wait "$child_pid" || status=$?

    [[ $status -eq 143 ]] || fail "SIGTERM must exit 143 after cleanup (got $status)"
    sig_output="$(<"${tmpdir}/sig.out")"
    assert_not_contains "$sig_output" "Failed at" "SIGTERM cleanup must not emit ERR trap output"
    assert_not_contains "$sig_output" "Trace:" "SIGTERM cleanup must not emit ERR trap trace"
    [[ -f "$first_snapshot_record" ]] || fail "test shim must record the live first snapshot path"
    first_snapshot_path="$(<"$first_snapshot_record")"
    [[ -n "$first_snapshot_path" && ! -e "$first_snapshot_path" ]] \
        || fail "first snapshot file must be removed on SIGTERM: $first_snapshot_path"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "SIGTERM during restow"
    sentinel_content="$(<"${run_tmpdir}/sentinel.txt")"
    [[ "$sentinel_content" == "keep" ]] || fail "unrelated sentinel content must stay unchanged"
}

assert_no_err_trap_trace() {
    local stdout="$1" stderr="$2" context="$3"
    assert_not_contains "$stdout" "Failed at" "$context must not emit ERR trap output on stdout"
    assert_not_contains "$stdout" "Trace:" "$context must not emit ERR trap trace on stdout"
    assert_not_contains "$stderr" "Failed at" "$context must not emit ERR trap output on stderr"
    assert_not_contains "$stderr" "Trace:" "$context must not emit ERR trap trace on stderr"
}

test_non_zero_exit_omits_err_trap_trace() {
    local tmpdir
    local test_home
    local run_tmpdir
    local stdout_file
    local stderr_file
    local stdout
    local stderr
    local help_stdout
    local expected_stderr
    local sentinel_content
    local status

    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    run_tmpdir="${tmpdir}/run-tmp"
    stdout_file="${tmpdir}/stdout"
    stderr_file="${tmpdir}/stderr"
    mkdir -p "$test_home" "$run_tmpdir"
    printf 'keep\n' > "${run_tmpdir}/sentinel.txt"

    help_stdout="$(
        TMPDIR="$run_tmpdir" HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --help </dev/null
    )"
    expected_stderr="$(printf 'Unknown option: --no-such-option\n%s' "$help_stdout")"

    status=0
    TMPDIR="$run_tmpdir" HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --no-such-option </dev/null >"$stdout_file" 2>"$stderr_file" || status=$?

    stdout="$(<"$stdout_file")"
    stderr="$(<"$stderr_file")"
    [[ $status -eq 1 ]] || fail "unknown option must exit 1 (got $status)"
    assert_no_err_trap_trace "$stdout" "$stderr" "unknown option"
    [[ ! -s "$stdout_file" ]] || fail "unknown option must not write to stdout (got: $stdout)"
    [[ "$stderr" == "$expected_stderr" ]] || fail "unknown option stderr must contain only the error and usage text"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "unknown option usage error"
    sentinel_content="$(<"${run_tmpdir}/sentinel.txt")"
    [[ "$sentinel_content" == "keep" ]] || fail "unrelated sentinel content must stay unchanged"

    status=0
    TMPDIR="$run_tmpdir" HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb bash "$ENVMAKER_SH" --source "a=${tmpdir}" --dotfiles-dir "$tmpdir" listdirs </dev/null >"$stdout_file" 2>"$stderr_file" || status=$?

    stdout="$(<"$stdout_file")"
    stderr="$(<"$stderr_file")"
    [[ $status -eq 1 ]] || fail "conflicting --source and --dotfiles-dir refusal must exit 1 (got $status)"
    assert_contains "$stderr" "Cannot combine --source with --dotfiles-dir" "refusal must report the conflict on stderr"
    assert_no_err_trap_trace "$stdout" "$stderr" "refused run"
    [[ ! -s "$stdout_file" ]] || fail "refused run must not write to stdout (got: $stdout)"
    assert_tmpdir_only_sentinel "$run_tmpdir" "sentinel.txt" "conflicting option refusal"
}

# Conflict checks: one execstow run reports the conflicts of every selected
# part. Each part is checked right before it changes anything; from the first
# part with a conflict on, nothing more is changed. Sets cf_* variables for a
# dotfiles tree with the parts parts/role/ and common/ (both selected, role
# first) and an executable post-stow hook that touches cf_marker.
conflict_fixture() {
    cf_root="$(mktemp -d "$TMPDIR/conflict.XXXXXX")"
    cf_home="${cf_root}/home"
    cf_repo="${cf_root}/dotfiles"
    cf_marker="${cf_root}/hook_ran"
    cf_common="${cf_repo}/common"
    cf_role="${cf_repo}/parts/role"
    mkdir -p "$cf_home" "${cf_root}/elsewhere" "${cf_repo}/rules" "${cf_repo}/hooks/post-stow.d"
    printf '#!/usr/bin/env bash\nexit 0\n' > "${cf_repo}/rules/role"
    chmod +x "${cf_repo}/rules/role"
    printf '#!/usr/bin/env bash\ntouch %q\n' "$cf_marker" > "${cf_repo}/hooks/post-stow.d/10-probe"
    chmod +x "${cf_repo}/hooks/post-stow.d/10-probe"
    write_dotfiles_config "$cf_home" "$cf_repo"
}

# Writes CONTENT to the package file PATH, creating its directories.
package_file() {
    mkdir -p "$(dirname "$1")"
    printf '%s\n' "$2" > "$1"
}

# Runs execstow COMMAND in MODE (real or dry-run) on the conflict fixture.
conflict_run() {
    local mode="$1"
    local stowcmd="$2"
    local args=(--yes)

    [[ "$mode" == real ]] || args+=(--dry-run)
    cf_mode="$mode"
    cf_status=0
    cf_output="$(with_test_home "$cf_home" bash "$ENVMAKER_SH" "${args[@]}" execstow "$stowcmd" </dev/null 2>&1)" || cf_status=$?
}

# The last run failed with COUNT conflicts in PARTS parts after APPLIED parts
# had been completed (real run), and ran no post-stow hook.
assert_stopped_with_conflicts() {
    local count="$1"
    local parts="$2"
    local applied="$3"
    local context="$4"
    local expected="execstow stopped: ${count} conflict(s) in ${parts} part(s), listed above; nothing was changed."

    if [[ "$cf_mode" == real ]]; then
        expected="execstow stopped: ${count} conflict(s) in ${parts} part(s), listed above; ${applied} part(s) were completed before the first problem, and the parts after it were only checked."
    fi
    [[ $cf_status -ne 0 ]] || fail "${context}: a run with conflicts must fail (output: ${cf_output})"
    assert_contains "$cf_output" "$expected" "${context}: the run must stop with all conflicts counted"
    assert_not_contains "$cf_output" "Processed " "${context}: a run with conflicts must not report success"
    [[ ! -e "$cf_marker" ]] || fail "${context}: post-stow hooks must not run after conflicts"
}

# The run succeeded and, in a real run, ran the post-stow hook.
assert_succeeded() {
    local mode="$1"
    local context="$2"

    [[ $cf_status -eq 0 ]] || fail "${context}: the run must succeed (output: ${cf_output})"
    assert_not_contains "$cf_output" "would cause conflicts" "${context}: no conflict may be reported"
    if [[ "$mode" == real ]]; then
        [[ -e "$cf_marker" ]] || fail "${context}: a successful real run must run the post-stow hook"
    fi
}

test_execstow_reports_conflicts_of_all_parts_in_one_run() {
    local stowcmd
    local mode
    local context

    for stowcmd in restow stow; do
        for mode in dry-run real; do
            context="${stowcmd} ${mode}"
            conflict_fixture
            package_file "${cf_common}/basepkg/.base-blocked" base
            package_file "${cf_common}/basepkg/.base-free" base
            package_file "${cf_role}/rolepkg/.role-blocked" role
            package_file "${cf_role}/rolepkg/.role-free" role
            ln -s "${cf_root}/elsewhere/base" "${cf_home}/.base-blocked"
            ln -s "${cf_root}/elsewhere/role" "${cf_home}/.role-blocked"
            # A pending backup in a part checked after the first conflict.
            printf 'mine\n' > "${cf_home}/.base-free"

            conflict_run "$mode" "$stowcmd"
            assert_contains "$cf_output" "existing target is not owned by stow: .base-blocked" "${context}: the common part's conflict must be reported"
            assert_contains "$cf_output" "existing target is not owned by stow: .role-blocked" "${context}: the role part's conflict must be reported in the same run"
            assert_contains "$cf_output" "WARNING! stowing basepkg in ${cf_common} would cause conflicts:" "${context}: each conflict must name its part"
            assert_contains "$cf_output" "WARNING! stowing rolepkg in ${cf_role} would cause conflicts:" "${context}: each conflict must name its part"
            assert_stopped_with_conflicts 2 2 0 "$context"
            assert_not_contains "$cf_output" "Backing up" "${context}: nothing may be backed up after a known conflict"
            [[ "$(readlink "${cf_home}/.base-blocked")" == "${cf_root}/elsewhere/base" ]] || fail "${context}: the common blocker must stay"
            [[ "$(readlink "${cf_home}/.role-blocked")" == "${cf_root}/elsewhere/role" ]] || fail "${context}: the role blocker must stay"
            [[ ! -e "${cf_home}/.role-free" && ! -L "${cf_home}/.role-free" ]] || fail "${context}: nothing may be linked"
            [[ -f "${cf_home}/.base-free" && ! -L "${cf_home}/.base-free" && "$(<"${cf_home}/.base-free")" == mine ]] \
                || fail "${context}: the file that a real run would back up must stay in place"
            [[ ! -e "${cf_home}/.base-free.orig" ]] || fail "${context}: no backup may be made"
        done
    done
}

# A part that conflicts with what an earlier part linked: the earlier part is
# applied, the conflicting part and later ones are not.
test_execstow_stops_at_a_conflict_with_an_earlier_part() {
    conflict_fixture
    package_file "${cf_role}/rolepkg/.shared" role
    package_file "${cf_role}/rolepkg/.role-free" role
    package_file "${cf_common}/basepkg/.shared" base
    package_file "${cf_common}/basepkg/.base-free" base

    conflict_run real stow
    assert_contains "$cf_output" "existing target is not owned by stow: .shared" "the conflict with the earlier part must be reported"
    assert_stopped_with_conflicts 1 1 1 "real stow"
    [[ "${cf_home}/.shared" -ef "${cf_role}/rolepkg/.shared" ]] || fail "the earlier part must be applied"
    [[ ! -e "${cf_home}/.base-free" && ! -L "${cf_home}/.base-free" ]] || fail "the conflicting part must not be applied"
}

# One part has a pending unfold and a pending backup next to unrelated
# blockers, and one blocker lies below the pending unfold. The dry-run must
# not skip them and the real run must report them before any preparation.
test_restow_reports_blockers_next_to_pending_backup_and_unfold() {
    local mode
    local shared_dir
    local fold_text
    local stow_bin="/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow"

    for mode in dry-run real; do
        conflict_fixture
        shared_dir="${cf_home}/.config/environment.d"
        package_file "${cf_common}/ownerpkg/.config/environment.d/90-owner.conf" owner
        package_file "${cf_role}/otherpkg/.config/environment.d/89-other.conf" other
        # Below the pending unfold: both parts ship this file.
        package_file "${cf_role}/otherpkg/.config/environment.d/90-owner.conf" other
        package_file "${cf_role}/otherpkg/.rolerc" role
        package_file "${cf_role}/otherpkg/.blocked" role
        mkdir -p "${cf_home}/.config"
        (cd "$cf_common" && with_test_home "$cf_home" "$stow_bin" --target="$cf_home" --stow ownerpkg)
        [[ -L "$shared_dir" ]] || fail "precondition setup must fold .config/environment.d into the common part"
        fold_text="$(readlink "$shared_dir")"
        printf 'mine\n' > "${cf_home}/.rolerc"
        ln -s "${cf_root}/elsewhere/blocked" "${cf_home}/.blocked"

        conflict_run "$mode" restow
        assert_contains "$cf_output" "existing target is not owned by stow: .blocked" "${mode}: a blocker next to pending preparation must be reported"
        assert_contains "$cf_output" "existing target is not owned by stow: .config/environment.d/90-owner.conf" "${mode}: a blocker below a pending unfold must be reported"
        assert_not_contains "$cf_output" "Skipping Stow simulation" "${mode}: no part may be skipped before its conflicts are known"
        assert_not_contains "$cf_output" ".rolerc" "${mode}: a file the preparation would back up is no conflict"
        assert_stopped_with_conflicts 2 1 0 "$mode"
        assert_not_contains "$cf_output" "Backing up" "${mode}: nothing may be backed up after a known conflict"
        assert_not_contains "$cf_output" "Unfolding" "${mode}: nothing may be unfolded after a known conflict"
        [[ "$(readlink "$shared_dir")" == "$fold_text" ]] || fail "${mode}: the folded link must stay unchanged"
        [[ "$(<"${cf_home}/.rolerc")" == mine && ! -e "${cf_home}/.rolerc.orig" ]] || fail "${mode}: the file must not be backed up"
        [[ "$(readlink "${cf_home}/.blocked")" == "${cf_root}/elsewhere/blocked" ]] || fail "${mode}: the blocker must stay"
        [[ ! -e "${cf_common}/ownerpkg/.config/environment.d/89-other.conf" ]] || fail "${mode}: nothing may be linked through the fold"
    done

    # Without the blockers, the same pending backup and unfold are no conflict.
    conflict_fixture
    shared_dir="${cf_home}/.config/environment.d"
    package_file "${cf_common}/ownerpkg/.config/environment.d/90-owner.conf" owner
    package_file "${cf_role}/otherpkg/.config/environment.d/89-other.conf" other
    package_file "${cf_role}/otherpkg/.rolerc" role
    mkdir -p "${cf_home}/.config"
    (cd "$cf_common" && with_test_home "$cf_home" "$stow_bin" --target="$cf_home" --stow ownerpkg)
    printf 'mine\n' > "${cf_home}/.rolerc"
    conflict_run real restow
    assert_succeeded real "pending preparation alone"
    [[ -d "$shared_dir" && ! -L "$shared_dir" ]] || fail "the fold must be unfolded"
    [[ "${shared_dir}/89-other.conf" -ef "${cf_role}/otherpkg/.config/environment.d/89-other.conf" ]] || fail "the role file must be linked"
    [[ "$(<"${cf_home}/.rolerc.orig")" == mine && "${cf_home}/.rolerc" -ef "${cf_role}/otherpkg/.rolerc" ]] || fail "the file must be backed up and linked"
}

# The check follows the real walk below a pending unfold: a nested fold that
# the real preparation unfolds in turn is no conflict.
test_restow_check_follows_nested_unfolds() {
    local stow_bin="/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow"

    conflict_fixture
    package_file "${cf_common}/ownerpkg/.apps/tool/owned.conf" owner
    package_file "${cf_role}/otherpkg/.apps/tool/other.conf" other
    # Nothing at .apps yet: Stow folds all of .apps into the common part.
    (cd "$cf_common" && with_test_home "$cf_home" "$stow_bin" --target="$cf_home" --stow ownerpkg)
    [[ -L "${cf_home}/.apps" ]] || fail "precondition setup must fold .apps into the common part"

    conflict_run dry-run restow
    assert_succeeded dry-run "nested unfold dry-run"
    assert_contains "$cf_output" "Would unfold directory symlink ${cf_home}/.apps (owned by" "dry-run must announce the top unfold"
    assert_contains "$cf_output" "Would unfold directory symlink ${cf_home}/.apps/tool (owned by" "dry-run must announce the nested unfold"
    [[ -L "${cf_home}/.apps" ]] || fail "dry-run must leave the fold in place"

    conflict_run real restow
    assert_succeeded real "nested unfold"
    assert_contains "$cf_output" "Unfolding directory symlink ${cf_home}/.apps/tool" "the real run must unfold the nested fold"
    [[ -d "${cf_home}/.apps/tool" && ! -L "${cf_home}/.apps/tool" ]] || fail "the nested fold must become a real directory"
    [[ "${cf_home}/.apps/tool/other.conf" -ef "${cf_role}/otherpkg/.apps/tool/other.conf" ]] || fail "the role file must be linked"
    [[ "${cf_home}/.apps/tool/owned.conf" -ef "${cf_common}/ownerpkg/.apps/tool/owned.conf" ]] || fail "the owner's file must stay linked"
}

# --ignore in ~/.stowrc or in the part's own .stowrc: the check and the
# preparation skip what the real Stow call skips.
test_execstow_honors_stowrc_ignore_patterns() {
    local location
    local mode
    local context

    for location in home part; do
        for mode in dry-run real; do
            context="${location} .stowrc ${mode}"
            conflict_fixture
            package_file "${cf_role}/rolepkg/.role-free" role
            package_file "${cf_common}/basepkg/.ignored" base
            package_file "${cf_common}/basepkg/.kept" base
            package_file "${cf_common}/basepkg/.valid" base
            if [[ "$location" == home ]]; then
                printf '%s\n' '--ignore=^\.ignored$ --ignore=^\.kept$' > "${cf_home}/.stowrc"
            else
                printf '%s\n' '--ignore=^\.ignored$ --ignore=^\.kept$' > "${cf_common}/.stowrc"
            fi
            ln -s "${cf_root}/elsewhere/ignored" "${cf_home}/.ignored"
            printf 'mine\n' > "${cf_home}/.kept"

            conflict_run "$mode" restow
            assert_succeeded "$mode" "$context"
            assert_not_contains "$cf_output" ".kept" "${context}: an ignored file must not be backed up"
            [[ "$(readlink "${cf_home}/.ignored")" == "${cf_root}/elsewhere/ignored" ]] || fail "${context}: the ignored link must stay"
            [[ "$(<"${cf_home}/.kept")" == mine && ! -e "${cf_home}/.kept.orig" ]] || fail "${context}: the ignored file must stay in place"
            if [[ "$mode" == real ]]; then
                [[ "${cf_home}/.valid" -ef "${cf_common}/basepkg/.valid" ]] || fail "${context}: the other file must be linked"
            fi
        done
    done
}

# --dotfiles in a part's .stowrc: the check and the preparation use Stow's
# mapped names.
test_execstow_maps_dotfiles_like_stow() {
    local mode

    for mode in dry-run real; do
        conflict_fixture
        package_file "${cf_role}/rolepkg/.free" role
        package_file "${cf_common}/basepkg/dot-mapped" base
        package_file "${cf_common}/basepkg/.alpha" base
        printf '%s\n' '--dotfiles' > "${cf_common}/.stowrc"
        ln -s "${cf_root}/elsewhere/mapped" "${cf_home}/.mapped"
        printf 'mine\n' > "${cf_home}/.alpha"

        conflict_run "$mode" restow
        assert_contains "$cf_output" "existing target is not owned by stow: .mapped" "${mode}: the mapped name's conflict must be reported"
        if [[ "$mode" == real ]]; then
            assert_stopped_with_conflicts 1 1 1 "$mode"
            [[ "${cf_home}/.free" -ef "${cf_role}/rolepkg/.free" ]] || fail "${mode}: the earlier part must be applied"
        else
            assert_stopped_with_conflicts 1 1 0 "$mode"
        fi
        [[ "$(<"${cf_home}/.alpha")" == mine && ! -e "${cf_home}/.alpha.orig" ]] || fail "${mode}: the conflicting part's file must not be backed up"
        [[ "$(readlink "${cf_home}/.mapped")" == "${cf_root}/elsewhere/mapped" ]] || fail "${mode}: the blocker must stay"
    done

    # Without the blocker, the mapped file is backed up and linked.
    for mode in dry-run real; do
        conflict_fixture
        package_file "${cf_role}/rolepkg/.free" role
        package_file "${cf_common}/basepkg/dot-rc" base
        printf '%s\n' '--dotfiles' > "${cf_common}/.stowrc"
        printf 'mine\n' > "${cf_home}/.rc"

        conflict_run "$mode" restow
        assert_succeeded "$mode" "mapped backup ${mode}"
        if [[ "$mode" == real ]]; then
            [[ "$(<"${cf_home}/.rc.orig")" == mine ]] || fail "the mapped target must be backed up"
            [[ "${cf_home}/.rc" -ef "${cf_common}/basepkg/dot-rc" ]] || fail "the mapped target must be linked"
        else
            assert_contains "$cf_output" "Would back up existing file ${cf_home}/.rc to ${cf_home}/.rc.orig" "dry-run must announce the mapped backup"
        fi
    done
}

# An earlier part installs ~/.stow-global-ignore; the later part's real Stow
# call reads it, and so does its check.
test_restow_honors_ignore_file_installed_by_an_earlier_part() {
    conflict_fixture
    package_file "${cf_role}/rolepkg/.stow-global-ignore" '\.ignored'
    package_file "${cf_common}/basepkg/.ignored" base
    package_file "${cf_common}/basepkg/.valid" base
    ln -s "${cf_root}/elsewhere/ignored" "${cf_home}/.ignored"

    conflict_run real restow
    assert_succeeded real "ignore file from an earlier part"
    [[ "${cf_home}/.stow-global-ignore" -ef "${cf_role}/rolepkg/.stow-global-ignore" ]] || fail "the earlier part must install the ignore file"
    [[ "$(readlink "${cf_home}/.ignored")" == "${cf_root}/elsewhere/ignored" ]] || fail "the ignored link must stay"
    [[ "${cf_home}/.valid" -ef "${cf_common}/basepkg/.valid" ]] || fail "the other file must be linked"
}

# A backup name that a package path needs is a conflict, in the same part
# (also with a numbered name) and in a later part. Backing up a file to a name
# that the next backup then moves aside again is none.
test_restow_reports_backup_name_collisions() {
    local mode

    for mode in dry-run real; do
        conflict_fixture
        package_file "${cf_role}/rolepkg/.alpha" role
        package_file "${cf_role}/rolepkg/.alpha.orig/child" role
        printf 'mine\n' > "${cf_home}/.alpha"
        conflict_run "$mode" restow
        assert_contains "$cf_output" "existing target .alpha.orig since neither a link nor a directory" "${mode}: the occupied backup name must be a conflict"
        assert_stopped_with_conflicts 1 1 0 "$mode same part"
        [[ "$(<"${cf_home}/.alpha")" == mine && ! -e "${cf_home}/.alpha.orig" ]] || fail "${mode}: the file must not be moved"

        conflict_fixture
        package_file "${cf_role}/rolepkg/.alpha" role
        package_file "${cf_role}/rolepkg/.alpha.orig.1/child" role
        printf 'mine\n' > "${cf_home}/.alpha"
        printf 'older\n' > "${cf_home}/.alpha.orig"
        conflict_run "$mode" restow
        assert_contains "$cf_output" "existing target .alpha.orig.1 since neither a link nor a directory" "${mode}: the numbered backup name must be a conflict"
        assert_stopped_with_conflicts 1 1 0 "$mode numbered"
        [[ "$(<"${cf_home}/.alpha")" == mine && "$(<"${cf_home}/.alpha.orig")" == older && ! -e "${cf_home}/.alpha.orig.1" ]] \
            || fail "${mode}: the files must stay in place"

        conflict_fixture
        package_file "${cf_role}/rolepkg/.alpha" role
        package_file "${cf_role}/rolepkg/.alpha.orig" role
        printf 'mine\n' > "${cf_home}/.alpha"
        conflict_run "$mode" restow
        assert_succeeded "$mode" "${mode} chained backups"
        if [[ "$mode" == real ]]; then
            [[ "$(<"${cf_home}/.alpha.orig.orig")" == mine ]] || fail "the moved file must be moved aside again"
            [[ "${cf_home}/.alpha.orig" -ef "${cf_role}/rolepkg/.alpha.orig" ]] || fail "the backup name must be linked"
        else
            assert_contains "$cf_output" "Would back up existing file ${cf_home}/.alpha.orig to ${cf_home}/.alpha.orig.orig" "dry-run must announce the second backup"
        fi
    done

    # A later part needs the backup name an earlier part used.
    conflict_fixture
    package_file "${cf_role}/rolepkg/.alpha" role
    package_file "${cf_common}/basepkg/.alpha.orig/child" base
    printf 'mine\n' > "${cf_home}/.alpha"
    conflict_run real restow
    assert_contains "$cf_output" "existing target .alpha.orig since neither a link nor a directory" "the earlier part's backup name must be a conflict for the later part"
    assert_stopped_with_conflicts 1 1 1 "later part"
    [[ "$(<"${cf_home}/.alpha.orig")" == mine && "${cf_home}/.alpha" -ef "${cf_role}/rolepkg/.alpha" ]] || fail "the earlier part must be applied"
}

# An earlier part restows its own fold into a real directory without an entry
# it ignores; the later part ships that entry. Real run only: the dry-run
# checks the later part against the fold as it is now, which still exposes
# that entry (documented dry-run scope).
test_restow_after_an_earlier_part_replaced_its_fold() {
    local stow_bin="/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow"

    conflict_fixture
    package_file "${cf_role}/rolepkg/.bundle/own" role
    package_file "${cf_role}/rolepkg/.bundle/stale" role
    package_file "${cf_role}/rolepkg/.stow-local-ignore" stale
    package_file "${cf_common}/basepkg/.bundle/stale" base
    (cd "$cf_role" && with_test_home "$cf_home" "$stow_bin" --target="$cf_home" --stow rolepkg)
    [[ -L "${cf_home}/.bundle" ]] || fail "precondition setup must fold .bundle into the role part"

    conflict_run real restow
    assert_succeeded real "replaced fold"
    [[ -d "${cf_home}/.bundle" && ! -L "${cf_home}/.bundle" ]] || fail "the fold must be a real directory"
    [[ "${cf_home}/.bundle/own" -ef "${cf_role}/rolepkg/.bundle/own" ]] || fail "the role file must be linked"
    [[ "${cf_home}/.bundle/stale" -ef "${cf_common}/basepkg/.bundle/stale" ]] || fail "the later part's file must be linked"
}

# A part whose preparation would move aside a Stow settings file in the home
# (~/.stowrc, ~/.stow-global-ignore) that its check read stops before any
# change: the real Stow call would run with other settings than the check.
test_restow_reports_settings_files_the_preparation_would_move() {
    local settings
    local mode
    local context
    local rule

    for settings in .stowrc .stow-global-ignore; do
        for mode in dry-run real; do
            context="${settings} ${mode}"
            rule='--ignore=^\.blocked$'
            [[ "$settings" == .stowrc ]] || rule='\.blocked'
            conflict_fixture
            package_file "${cf_role}/rolepkg/.blocked" role
            package_file "${cf_role}/rolepkg/${settings}" '# package settings'
            printf '%s\n' "$rule" > "${cf_home}/${settings}"
            ln -s "${cf_root}/elsewhere/blocked" "${cf_home}/.blocked"

            conflict_run "$mode" restow
            assert_contains "$cf_output" "backing up existing target ${settings} to ${settings}.orig would change the Stow settings" "${context}: moving the settings file must be reported"
            assert_stopped_with_conflicts 1 1 0 "$context"
            assert_not_contains "$cf_output" "Backing up" "${context}: nothing may be backed up"
            [[ -f "${cf_home}/${settings}" && ! -L "${cf_home}/${settings}" && "$(<"${cf_home}/${settings}")" == "$rule" ]] \
                || fail "${context}: the settings file must stay in place"
            [[ ! -e "${cf_home}/${settings}.orig" ]] || fail "${context}: no backup may be made"
            [[ "$(readlink "${cf_home}/.blocked")" == "${cf_root}/elsewhere/blocked" ]] || fail "${context}: the ignored link must stay"
        done
    done
}

test_execstow_preserves_settings_symlink_chains() {
    local stowcmd mode variant context package settings link source destination rule actual_link

    for stowcmd in stow restow; do
        for mode in dry-run real; do
            for variant in home-rc part-rc global-ignore local-ignore future numbered unrelated shadowed; do
                context="$stowcmd $mode $variant"
                conflict_fixture
                package="$cf_role/rolepkg"
                settings="$cf_home/.stowrc"
                link=.prefs
                source=.prefs
                rule='--ignore=^\.blocked$'
                case "$variant" in
                    home-rc)
                        link=.settings-link
                        ln -s .prefs "$cf_home/.settings-link"
                        ;;
                    part-rc)
                        settings="$cf_role/.stowrc"
                        mkdir -p "$cf_home/rules/child"
                        ln -s rules/child "$cf_home/alias"
                        link="$cf_home/alias/../.prefs"
                        source=rules/.prefs
                        ;;
                    global-ignore|shadowed)
                        settings="$cf_home/.stow-global-ignore"
                        rule='\.blocked'
                        if [[ "$variant" == shadowed ]]; then
                            package_file "$package/.stow-local-ignore" "$rule"
                        fi
                        ;;
                    local-ignore)
                        settings="$package/.stow-local-ignore"
                        link="$cf_home/.prefs"
                        rule='\.blocked'
                        ;;
                    future)
                        link=.prefs.orig
                        ;;
                    numbered)
                        link=.prefs.orig.1
                        printf 'older backup\n' > "$cf_home/.prefs.orig"
                        ;;
                    unrelated)
                        link=.separate-settings
                        package_file "$cf_home/$link" "$rule"
                        ;;
                esac

                destination="$source.orig"
                [[ "$variant" != numbered ]] || destination="$destination.1"
                package_file "$package/$source" packaged
                package_file "$package/.free" packaged
                package_file "$cf_home/$source" "$rule"
                package_file "$cf_root/expected-prefs" "$rule"
                ln -s "$link" "$settings"
                if [[ "$variant" != future && "$variant" != numbered ]]; then
                    package_file "$package/.blocked" packaged
                    ln -s "$cf_root/elsewhere/blocked" "$cf_home/.blocked"
                fi

                conflict_run "$mode" "$stowcmd"
                if [[ "$variant" == unrelated || "$variant" == shadowed ]]; then
                    assert_succeeded "$mode" "$context"
                    if [[ "$mode" == real ]]; then
                        cmp -s "$cf_home/$destination" "$cf_root/expected-prefs" || fail "$context: the unrelated backup must be made"
                        [[ "$cf_home/$source" -ef "$package/$source" ]] || fail "$context: the package file must be linked"
                        [[ "$cf_home/.free" -ef "$package/.free" ]] || fail "$context: the other package file must be linked"
                    else
                        assert_contains "$cf_output" "Would back up existing file $cf_home/$source to $cf_home/$destination" \
                            "$context: the unrelated backup must be shown"
                    fi
                else
                    assert_stopped_with_conflicts 1 1 0 "$context"
                    assert_contains "$cf_output" "backing up existing target $source to $destination would change the Stow settings read through $settings" \
                        "$context: the diagnostic must identify the backup and settings file"
                    assert_not_contains "$cf_output" "Backing up" "$context: preparation must stop before any backup"
                fi

                if [[ "$mode" == dry-run || "$variant" != unrelated && "$variant" != shadowed ]]; then
                    [[ -f "$cf_home/$source" && ! -L "$cf_home/$source" ]] && cmp -s "$cf_home/$source" "$cf_root/expected-prefs" \
                        || fail "$context: the source must stay in place"
                    [[ ! -e "$cf_home/$destination" && ! -L "$cf_home/$destination" ]] || fail "$context: the backup must not exist"
                    [[ ! -e "$cf_home/.free" && ! -L "$cf_home/.free" ]] || fail "$context: no package file may be linked"
                fi
                actual_link=$(readlink "$settings") || fail "$context: the settings link must exist"
                [[ "$actual_link" == "$link" ]] || fail "$context: the settings link must stay in place"
                if [[ "$variant" == numbered ]]; then
                    printf 'older backup\n' > "$cf_root/expected-older"
                    cmp -s "$cf_home/.prefs.orig" "$cf_root/expected-older" || fail "$context: the previous backup must stay in place"
                elif [[ "$variant" != future ]]; then
                    actual_link=$(readlink "$cf_home/.blocked") || fail "$context: the ignored link must exist"
                    [[ "$actual_link" == "$cf_root/elsewhere/blocked" ]] || fail "$context: the ignored link must stay in place"
                fi
            done
        done
    done
}

# Two packages of one part under one nested foreign fold: each unfold is
# planned once.
test_restow_unfolds_one_nested_fold_for_two_packages() {
    local mode
    local count
    local stow_bin="/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow"

    for mode in dry-run real; do
        conflict_fixture
        package_file "${cf_common}/owner/.bundle/tool/keep" owner
        (cd "$cf_common" && with_test_home "$cf_home" "$stow_bin" --target="$cf_home" --stow owner)
        [[ -L "${cf_home}/.bundle" ]] || fail "precondition setup must fold .bundle into the common part"
        package_file "${cf_role}/extra/.bundle/tool/alpha" alpha
        package_file "${cf_role}/second/.bundle/tool/beta" beta

        conflict_run "$mode" restow
        assert_succeeded "$mode" "two packages ${mode}"
        assert_not_contains "$cf_output" "could not readlink" "${mode}: no unfold may be replayed"
        if [[ "$mode" == dry-run ]]; then
            count="$(grep -c "Would unfold directory symlink ${cf_home}/.bundle/tool " <<<"$cf_output" || true)"
            [[ "$count" == 1 ]] || fail "dry-run must announce the nested unfold once (found ${count})"
        else
            [[ "${cf_home}/.bundle/tool/keep" -ef "${cf_common}/owner/.bundle/tool/keep" ]] || fail "the owner's file must stay reachable"
            [[ "${cf_home}/.bundle/tool/alpha" -ef "${cf_role}/extra/.bundle/tool/alpha" ]] || fail "the first package must be linked"
            [[ "${cf_home}/.bundle/tool/beta" -ef "${cf_role}/second/.bundle/tool/beta" ]] || fail "the second package must be linked"
        fi
    done
}

# Unfolding a foreign fold keeps every path it exposed, also one that the
# incoming part's own .stowrc ignores.
test_unfold_keeps_fold_entries_the_incoming_part_ignores() {
    local mode
    local tmpdir
    local output
    local stow_bin="/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow"

    for mode in dry-run real; do
        conflict_fixture
        package_file "${cf_repo}/parts/unselected/owner/.bundle/keep" owner
        printf '#!/usr/bin/env bash\nexit 1\n' > "${cf_repo}/rules/unselected"
        chmod +x "${cf_repo}/rules/unselected"
        (cd "${cf_repo}/parts/unselected" && with_test_home "$cf_home" "$stow_bin" --target="$cf_home" --stow owner)
        [[ -L "${cf_home}/.bundle" ]] || fail "precondition setup must fold .bundle into the unselected part"
        package_file "${cf_common}/basepkg/.bundle/new" base
        printf '%s\n' '--ignore=keep$' > "${cf_common}/.stowrc"

        conflict_run "$mode" restow
        assert_succeeded "$mode" "ignored fold entry ${mode}"
        if [[ "$mode" == real ]]; then
            [[ -d "${cf_home}/.bundle" && ! -L "${cf_home}/.bundle" ]] || fail "the fold must be unfolded"
            [[ "${cf_home}/.bundle/keep" -ef "${cf_repo}/parts/unselected/owner/.bundle/keep" ]] || fail "the existing entry must stay reachable"
            [[ "${cf_home}/.bundle/new" -ef "${cf_common}/basepkg/.bundle/new" ]] || fail "the new file must be linked"
        else
            [[ -L "${cf_home}/.bundle" ]] || fail "dry-run must leave the fold in place"
        fi
    done

    # The same through the legacy completion importer.
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    setup_completion_fixture "$tmpdir"
    seed_shellinclude_fold "$completion_home" "$completion_dotfiles"
    mkdir -p "${completion_dotfiles}/parts/application/printf"
    printf '%s\n' '--ignore=owner\.sh$' > "${completion_dotfiles}/parts/application/printf/.stowrc"
    output="$(with_test_home "$completion_home" bash "$ADD_COMPLETION_SH" printf < "$completion_input" 2>&1)" \
        || fail "the import must succeed (output: ${output})"
    [[ "${completion_home}/.shellinclude/owner.sh" -ef "${completion_dotfiles}/common/ownerpkg/.shellinclude/owner.sh" ]] \
        || fail "the importer must keep the existing entry reachable"
    [[ "${completion_home}/.shellinclude/completions_printf.sh" -ef "$completion_source" ]] || fail "the completion must be linked"
}

# A real Stow call that fails in a part whose check passed: that part may be
# partly changed, the later parts are only checked, and the summary says so.
test_execstow_summary_after_a_failed_stow_call() {
    local mode

    for mode in dry-run real; do
        conflict_fixture
        package_file "${cf_role}/rolepkg/.alpha" role
        package_file "${cf_role}/rolepkg/locked/new" role
        package_file "${cf_common}/basepkg/.later-blocked" base
        package_file "${cf_common}/basepkg/.later-free" base
        printf 'mine\n' > "${cf_home}/.alpha"
        mkdir "${cf_home}/locked"
        ln -s "${cf_root}/elsewhere/later" "${cf_home}/.later-blocked"
        chmod 555 "${cf_home}/locked"
        conflict_run "$mode" restow
        chmod 755 "${cf_home}/locked"

        assert_contains "$cf_output" "existing target is not owned by stow: .later-blocked" "${mode}: the later part must still be checked"
        [[ $cf_status -ne 0 ]] || fail "${mode}: the run must fail (output: ${cf_output})"
        [[ ! -e "$cf_marker" ]] || fail "${mode}: post-stow hooks must not run"
        [[ ! -e "${cf_home}/.later-free" && ! -L "${cf_home}/.later-free" ]] || fail "${mode}: the later part must not be applied"
        if [[ "$mode" == real ]]; then
            assert_contains "$cf_output" "Stow failed in ${cf_role} (exit " "the failed Stow call must be reported"
            assert_contains "$cf_output" "that part may be partly changed" "the failed part must be called partly changed"
            assert_contains "$cf_output" "execstow stopped: 1 conflict(s) in 1 part(s) and a failed Stow call in 1 part(s), which may be partly changed, listed above; 0 part(s) were completed before the first problem, and the parts after it were only checked." "the summary must separate conflicts from the failed call"
            assert_not_contains "$cf_output" "nothing was changed" "the summary must not claim that nothing changed"
            [[ "$(<"${cf_home}/.alpha.orig")" == mine ]] || fail "precondition: the failed part had backed up its file"
        else
            assert_stopped_with_conflicts 1 1 0 "$mode"
            [[ "$(<"${cf_home}/.alpha")" == mine && ! -e "${cf_home}/.alpha.orig" ]] || fail "dry-run must change nothing"
        fi
    done
}

# A selected part that is a symlink to a directory is checked like any other.
test_execstow_checks_symlinked_parts() {
    local mode

    for mode in dry-run real; do
        conflict_fixture
        package_file "${cf_repo}/realrole/rolepkg/.role-blocked" role
        mkdir -p "${cf_repo}/parts"
        ln -s ../realrole "${cf_repo}/parts/role"
        package_file "${cf_common}/basepkg/.common-blocked" base
        ln -s "${cf_root}/elsewhere/role" "${cf_home}/.role-blocked"
        ln -s "${cf_root}/elsewhere/common" "${cf_home}/.common-blocked"

        conflict_run "$mode" restow
        assert_contains "$cf_output" "existing target is not owned by stow: .role-blocked" "${mode}: the symlinked part must be checked"
        assert_contains "$cf_output" "existing target is not owned by stow: .common-blocked" "${mode}: the other part must be checked"
        assert_stopped_with_conflicts 2 2 0 "$mode"
        [[ "$(readlink "${cf_home}/.role-blocked")" == "${cf_root}/elsewhere/role" ]] || fail "${mode}: the role blocker must stay"
        [[ "$(readlink "${cf_home}/.common-blocked")" == "${cf_root}/elsewhere/common" ]] || fail "${mode}: the common blocker must stay"
    done
}

# A part whose packages cannot be listed stops the run instead of counting as
# empty.
test_execstow_stops_when_a_part_cannot_be_listed() {
    local mode

    for mode in dry-run real; do
        conflict_fixture
        package_file "${cf_role}/rolepkg/.role-free" role
        package_file "${cf_common}/basepkg/.base-free" base
        chmod 311 "$cf_common"
        conflict_run "$mode" restow
        chmod 755 "$cf_common"
        [[ $cf_status -ne 0 ]] || fail "${mode}: an unlistable part must fail the run (output: ${cf_output})"
        assert_contains "$cf_output" "Stopped before Stow in ${cf_common}: its packages could not be listed." "${mode}: the listing failure must be reported"
        [[ ! -e "$cf_marker" ]] || fail "${mode}: post-stow hooks must not run"
    done
}

# Fold fixtures for the target preparation walk (bin/stow_prepare.pl), run
# through a real caller: "import" (util/add-zsh-completion.sh) or "stow" and
# "restow" (envmaker.sh execstow). Sets fx_* variables: fx_pkg is the package
# directory, fx_top the top-level directory it ships, fx_stow_log records every
# Stow call of the importer (a wrapper around the real Stow).
fold_fixture() {
    fx_caller="$1"
    fx_root="$(mktemp -d "$TMPDIR/fold.XXXXXX")"
    fx_home="${fx_root}/home"
    fx_repo="${fx_root}/repo"
    fx_ext="${fx_root}/external"
    fx_stow_log="${fx_root}/stow.log"
    fx_umask=022
    mkdir -p "$fx_home" "$fx_ext" "${fx_repo}/parts/application" "${fx_repo}/common"
    write_dotfiles_config "$fx_home" "$fx_repo"
    if [[ "$fx_caller" == import ]]; then
        fx_stow_dir="${fx_repo}/parts/application/printf"
        fx_pkg="${fx_stow_dir}/completions"
        fx_top=".shellinclude"
    else
        fx_stow_dir="${fx_repo}/common"
        fx_pkg="${fx_stow_dir}/app"
        fx_top="tree"
    fi
    mkdir -p "${fx_pkg}/${fx_top}"
    printf 'package\n' > "${fx_pkg}/${fx_top}/pkgfile"
    printf '#!/usr/bin/env bash\nprintf "called\\n" >> %q\nexec %q "$@"\n' \
        "$fx_stow_log" "/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow" > "${fx_root}/stow-wrapper"
    chmod +x "${fx_root}/stow-wrapper"
}

# Runs the fixture's caller; extra NAME=VALUE arguments go into its environment.
fold_run() {
    fx_status=0
    if [[ "$fx_caller" == import ]]; then
        fx_output="$(
            umask "$fx_umask"
            printf '#compdef printf\n' |
                with_test_home "$fx_home" env ENVMAKER_STOW_EXEC="${fx_root}/stow-wrapper" "$@" \
                    bash "$ADD_COMPLETION_SH" printf 2>&1
        )" || fx_status=$?
    else
        fx_output="$(
            umask "$fx_umask"
            with_test_home "$fx_home" env "$@" bash "$ENVMAKER_SH" --yes execstow "$fx_caller" </dev/null 2>&1
        )" || fx_status=$?
    fi
}

# Stow must not have run: the importer's wrapper never logged a call, and
# execstow stopped before Stow and linked nothing.
assert_stow_not_run() {
    local context="$1"

    [[ $fx_status -ne 0 ]] || fail "${context}: the caller must fail (output: ${fx_output})"
    if [[ "$fx_caller" == import ]]; then
        [[ ! -e "$fx_stow_log" ]] || fail "${context}: the importer must not run Stow"
        assert_contains "$fx_output" "GNU Stow did not run" "${context}: the importer must say that Stow did not run"
    else
        assert_contains "$fx_output" "Stopped before Stow" "${context}: execstow must stop before Stow"
    fi
    [[ ! -L "${fx_home}/${fx_top}/pkgfile" ]] || fail "${context}: nothing may be linked"
}

test_backup_hard_link_unavailable() {
    local command
    for command in stow restow; do
        fold_fixture "$command"
        mkdir -p "${fx_home}/${fx_top}"
        printf 'original\n' > "${fx_home}/${fx_top}/pkgfile"
        printf 'older backup\n' > "${fx_home}/${fx_top}/pkgfile.orig"
        fold_run PERL5OPT="-I${REPO_ROOT}/tests -MStowPrepareFault" \
            DFT_PREPARE_FAULT=backup-unavailable DFT_PREPARE_FAULT_NAME=pkgfile
        assert_stow_not_run "$command hard link unavailable"
        assert_file_content "${fx_home}/${fx_top}/pkgfile" original "the source stays"
        assert_file_content "${fx_home}/${fx_top}/pkgfile.orig" "older backup" "the older backup stays"
        assert_absent "${fx_home}/${fx_top}/pkgfile.orig.1" "no fallback backup was made"
        assert_contains "$fx_output" "move the conflict aside" "the error gives a way to retry"
    done
}

test_backup_creates_no_clobber_link() {
    local command
    for command in stow restow; do
        fold_fixture "$command"
        mkdir -p "${fx_home}/${fx_top}"
        printf 'original\n' > "${fx_home}/${fx_top}/pkgfile"
        fold_run PERL5OPT="-I${REPO_ROOT}/tests -MStowPrepareFault" \
            DFT_PREPARE_FAULT=backup-occupied DFT_PREPARE_FAULT_NAME=pkgfile
        assert_stow_not_run "$command backup destination became occupied"
        assert_file_content "${fx_home}/${fx_top}/pkgfile" original "the source stays"
        assert_file_content "${fx_home}/${fx_top}/pkgfile.orig" human "the arriving backup stays"
        assert_contains "$fx_output" "move the conflict aside" "the error gives a way to retry"
    done
}

test_backup_rechecks_source_before_unlink() {
    local command
    for command in stow restow; do
        fold_fixture "$command"
        mkdir -p "${fx_home}/${fx_top}"
        printf 'original\n' > "${fx_home}/${fx_top}/pkgfile"
        fold_run PERL5OPT="-I${REPO_ROOT}/tests -MStowPrepareFault" \
            DFT_PREPARE_FAULT=backup-source-replaced DFT_PREPARE_FAULT_NAME=pkgfile
        assert_stow_not_run "$command source replaced after link"
        assert_file_content "${fx_home}/${fx_top}/pkgfile" human "the replacement stays"
        assert_file_content "${fx_home}/${fx_top}/pkgfile.orig" original "the backup stays"
        [[ "${fx_home}/${fx_top}/pkgfile.orig" -ef "${fx_home}/${fx_top}/pkgfile.moved" ]] \
            || fail "$command: the backup must be a hard link to the original"
        assert_contains "$fx_output" "source changed during the backup" "the error names the changed source"
    done
}

# Prints type, exact link text, mode and contents of PATH and everything below
# it, without following symlinks.
snapshot() {
    python3 -I -c '
import os, stat, sys
def walk(path, rel):
    st = os.lstat(path)
    mode = oct(stat.S_IMODE(st.st_mode))
    if stat.S_ISLNK(st.st_mode):
        print(repr(rel), "link", repr(os.readlink(path)))
    elif stat.S_ISDIR(st.st_mode):
        print(repr(rel), "dir", mode)
        for name in sorted(os.listdir(path)):
            walk(os.path.join(path, name), rel + "/" + name)
    else:
        with open(path, "rb") as handle:
            print(repr(rel), "file", mode, repr(handle.read()))
walk(sys.argv[1], ".")
' "$1"
}

# Top-level home entries, without the files the target guard creates itself.
home_entries_without_guard() {
    (cd "$fx_home" && find . -mindepth 1 -maxdepth 1 ! -name .envmaker-lock ! -name .envmaker-owner.json -print | LC_ALL=C sort)
}

# Relative link text from $HOME to a path inside the fixture repository.
repo_link() {
    printf '../repo/%s' "${1#"$fx_repo"/}"
}

test_prepare_never_walks_through_refused_ancestor() {
    local caller
    local other
    local owner
    local before_ext
    local before_owner
    local before_other

    for caller in import restow; do
        # Ancestor symlink to a directory outside the repository; below it, a
        # link that would be an eligible fold if the walk went through.
        fold_fixture "$caller"
        other="${fx_repo}/owners/other/nested"
        mkdir -p "$other" "${fx_pkg}/${fx_top}/nested"
        printf 'kept\n' > "${other}/keep"
        printf 'new\n' > "${fx_pkg}/${fx_top}/nested/add"
        ln -s "$other" "${fx_ext}/nested"
        ln -s "$fx_ext" "${fx_home}/${fx_top}"
        before_ext="$(snapshot "$fx_ext")"
        before_other="$(snapshot "${fx_repo}/owners")"
        fold_run
        [[ $fx_status -ne 0 ]] || fail "${caller}: Stow must refuse the external ancestor (output: ${fx_output})"
        assert_not_contains "$fx_output" "Unfolding" "${caller}: nothing below a refused ancestor may be unfolded"
        [[ "$(snapshot "$fx_ext")" == "$before_ext" ]] || fail "${caller}: the external directory must stay unchanged"
        [[ "$(snapshot "${fx_repo}/owners")" == "$before_other" ]] || fail "${caller}: the other source must stay unchanged"
        [[ "$(readlink "${fx_home}/${fx_top}")" == "$fx_ext" ]] || fail "${caller}: the external ancestor must stay"

        # Ancestor folded into the current Stow directory: Stow's own business.
        fold_fixture "$caller"
        owner="${fx_stow_dir}/owner/${fx_top}"
        other="${fx_repo}/owners/other/nested"
        mkdir -p "$owner" "$other" "${fx_pkg}/${fx_top}/nested"
        printf 'owned\n' > "${owner}/own"
        printf 'kept\n' > "${other}/keep"
        printf 'new\n' > "${fx_pkg}/${fx_top}/nested/add"
        ln -s "$other" "${owner}/nested"
        ln -s "$(repo_link "$owner")" "${fx_home}/${fx_top}"
        before_owner="$(snapshot "${fx_stow_dir}/owner")"
        before_other="$(snapshot "${fx_repo}/owners")"
        fold_run
        assert_not_contains "$fx_output" "Unfolding" "${caller}: a fold into the current Stow directory is left to Stow"
        [[ "$(snapshot "${fx_stow_dir}/owner")" == "$before_owner" ]] || fail "${caller}: the current package source must stay unchanged (output: ${fx_output})"
        [[ "$(snapshot "${fx_repo}/owners")" == "$before_other" ]] || fail "${caller}: the other source must stay unchanged"
    done
}

test_execstow_creates_and_backs_up_only_below_real_directories() {
    local legacy
    local before

    # "stow" creates missing directories only after unfolding an eligible fold,
    # never inside the fold's source.
    fold_fixture stow
    legacy="${fx_repo}/owners/legacy/tree"
    mkdir -p "$legacy" "${fx_pkg}/tree/new"
    printf 'owned\n' > "${legacy}/keep"
    printf 'new\n' > "${fx_pkg}/tree/new/add"
    ln -s "$legacy" "${fx_home}/tree"
    before="$(snapshot "${fx_repo}/owners")"
    fold_run
    [[ $fx_status -eq 0 ]] || fail "stow over an eligible fold must succeed (output: ${fx_output})"
    [[ "$(snapshot "${fx_repo}/owners")" == "$before" ]] || fail "stow must not create directories inside a folded source"
    [[ -d "${fx_home}/tree/new" && ! -L "${fx_home}/tree/new" ]] || fail "stow must create the new directory in the home"
    [[ "${fx_home}/tree/new/add" -ef "${fx_pkg}/tree/new/add" ]] || fail "stow must link the new file"
    [[ "${fx_home}/tree/keep" -ef "${legacy}/keep" ]] || fail "the owner's file must stay linked"

    # "stow" below an external ancestor creates nothing there.
    fold_fixture stow
    mkdir -p "${fx_pkg}/tree/new"
    printf 'external\n' > "${fx_ext}/keep"
    printf 'new\n' > "${fx_pkg}/tree/new/add"
    ln -s "$fx_ext" "${fx_home}/tree"
    before="$(snapshot "$fx_ext")"
    fold_run
    [[ $fx_status -ne 0 ]] || fail "Stow must refuse the external ancestor (output: ${fx_output})"
    [[ "$(snapshot "$fx_ext")" == "$before" ]] || fail "stow must not create directories through an external ancestor"

    # "restow" never moves a file aside through an external ancestor.
    fold_fixture restow
    mkdir -p "${fx_pkg}/tree/new" "${fx_ext}/new"
    printf 'regular conflict\n' > "${fx_ext}/new/add"
    printf 'new\n' > "${fx_pkg}/tree/new/add"
    ln -s "$fx_ext" "${fx_home}/tree"
    before="$(snapshot "$fx_ext")"
    fold_run
    [[ $fx_status -ne 0 ]] || fail "Stow must refuse the external ancestor (output: ${fx_output})"
    assert_not_contains "$fx_output" "Backing up" "no backup may happen through an external ancestor"
    [[ "$(snapshot "$fx_ext")" == "$before" ]] || fail "the external file must not be moved to .orig"
}

test_prepare_skips_paths_stow_ignores() {
    local caller
    local other
    local before

    for caller in import restow; do
        fold_fixture "$caller"
        other="${fx_repo}/owners/other/nested"
        mkdir -p "$other" "${fx_pkg}/${fx_top}/nested" "${fx_home}/${fx_top}"
        printf 'kept\n' > "${other}/keep"
        printf 'ignored\n' > "${fx_pkg}/${fx_top}/nested/add"
        printf 'nested\n' > "${fx_pkg}/.stow-local-ignore"
        ln -s "$(repo_link "$other" | sed 's,^,../,')" "${fx_home}/${fx_top}/nested"
        [[ -d "${fx_home}/${fx_top}/nested" ]] || fail "${caller}: precondition: the ignored fold must resolve"
        before="$(snapshot "${fx_home}/${fx_top}/nested")"
        fold_run
        [[ $fx_status -eq 0 ]] || fail "${caller}: the run must succeed (output: ${fx_output})"
        assert_not_contains "$fx_output" "Unfolding" "${caller}: an ignored path must not be unfolded"
        [[ "$(snapshot "${fx_home}/${fx_top}/nested")" == "$before" ]] || fail "${caller}: the ignored fold must survive verbatim"
        [[ ! -e "${other}/add" ]] || fail "${caller}: nothing may be linked into the ignored fold"
        [[ "${fx_home}/${fx_top}/pkgfile" -ef "${fx_pkg}/${fx_top}/pkgfile" ]] || fail "${caller}: the package file must be linked"
    done
}

test_prepare_resolves_links_physically_and_keeps_exact_text() {
    local caller
    local before

    for caller in import restow; do
        # ../repo/hop/../owner: the kernel resolves hop first, so the link
        # points outside the repository and must be left alone.
        fold_fixture "$caller"
        mkdir -p "${fx_repo}/owner" "${fx_ext}/owner" "${fx_ext}/inner"
        printf 'inside\n' > "${fx_repo}/owner/inside"
        printf 'outside\n' > "${fx_ext}/owner/outside"
        ln -s "${fx_ext}/inner" "${fx_repo}/hop"
        ln -s "../repo/hop/../owner" "${fx_home}/${fx_top}"
        [[ -e "${fx_home}/${fx_top}/outside" ]] || fail "${caller}: precondition: the link must expose the outside directory"
        before="$(snapshot "${fx_home}/${fx_top}")"
        fold_run
        assert_not_contains "$fx_output" "Unfolding" "${caller}: a link resolving outside the repository must not be unfolded"
        [[ "$(snapshot "${fx_home}/${fx_top}")" == "$before" ]] || fail "${caller}: the link must keep its exact text"
        [[ -e "${fx_home}/${fx_top}/outside" && ! -e "${fx_home}/${fx_top}/inside" ]] || fail "${caller}: the exposed entries must not change"

        # Link text that ends in a newline names a different directory.
        fold_fixture "$caller"
        mkdir -p "${fx_repo}/owner" "${fx_repo}/owner"$'\n'
        printf 'wrong\n' > "${fx_repo}/owner/wrong"
        printf 'right\n' > "${fx_repo}/owner"$'\n'"/right"
        ln -s "../repo/owner"$'\n' "${fx_home}/${fx_top}"
        fold_run
        [[ $fx_status -eq 0 ]] || fail "${caller}: the run must succeed (output: ${fx_output})"
        [[ -d "${fx_home}/${fx_top}" && ! -L "${fx_home}/${fx_top}" ]] || fail "${caller}: the fold must be unfolded"
        [[ "$(<"${fx_home}/${fx_top}/right")" == "right" ]] || fail "${caller}: the unfolded entry must come from the exact link target"
        [[ ! -e "${fx_home}/${fx_top}/wrong" && ! -L "${fx_home}/${fx_top}/wrong" ]] || fail "${caller}: no entry may come from the truncated name"
        python3 -I -c 'import os, sys; sys.exit(os.readlink(sys.argv[1]) != "../../repo/owner\n/right")' "${fx_home}/${fx_top}/right" \
            || fail "${caller}: the entry link must keep the exact link text"
    done
}

test_prepare_stops_before_stow_when_an_intermediate_directory_is_inaccessible() {
    local caller
    local before

    for caller in import restow; do
        fold_fixture "$caller"
        mkdir -p "${fx_repo}/denied/owner"
        printf 'owner\n' > "${fx_repo}/denied/owner/keep"
        ln -s "denied/owner" "${fx_repo}/owner"
        ln -s "../repo/owner" "${fx_home}/${fx_top}"
        before="$(snapshot "${fx_home}/${fx_top}")"
        chmod 000 "${fx_repo}/denied"
        fold_run
        chmod 755 "${fx_repo}/denied"
        assert_stow_not_run "${caller} inaccessible intermediate directory"
        assert_contains "$fx_output" "cannot inspect" "${caller}: the inspection failure must be reported"
        [[ "$(snapshot "${fx_home}/${fx_top}")" == "$before" ]] || fail "${caller}: the link must stay unchanged"
    done
}

test_prepare_refuses_occupied_destination_and_rechecks_the_link() {
    local caller
    local mode
    local owner
    local text
    local before_owner
    local home_entries
    local fault_env

    for caller in import restow; do
        for mode in swap-before-recheck directory-before-mkdir directory-before-restore entry-link-fails; do
            fold_fixture "$caller"
            owner="${fx_repo}/owners/o/${fx_top}"
            mkdir -p "$owner"
            printf 'owner\n' > "${owner}/keep"
            text="$(repo_link "$owner")"
            ln -s "$text" "${fx_home}/${fx_top}"
            before_owner="$(snapshot "${fx_repo}/owners")"
            home_entries="$(home_entries_without_guard)"
            fault_env=(PERL5OPT="-I${REPO_ROOT}/tests -MStowPrepareFault"
                DFT_PREPARE_FAULT="$mode" DFT_PREPARE_FAULT_NAME="$fx_top" DFT_PREPARE_FAULT_SWAP="$fx_ext")
            fold_run "${fault_env[@]}"
            assert_stow_not_run "${caller} ${mode}"
            [[ "$(snapshot "${fx_repo}/owners")" == "$before_owner" ]] || fail "${caller} ${mode}: the owner source must stay unchanged"
            case "$mode" in
                swap-before-recheck)
                    assert_contains "$fx_output" "changed during inspection" "${caller}: the recheck must refuse"
                    assert_not_contains "$fx_output" "already removed" "${caller}: the recheck runs before the link is removed"
                    [[ "$(readlink "${fx_home}/${fx_top}")" == "$fx_ext" ]] || fail "${caller}: the changed link must not be replaced"
                    ;;
                directory-before-mkdir|directory-before-restore)
                    [[ -d "${fx_home}/${fx_top}" && ! -L "${fx_home}/${fx_top}" ]] || fail "${caller} ${mode}: the arriving directory must stay"
                    [[ "$(cd "${fx_home}/${fx_top}" && find . -mindepth 1 -print)" == "./sentinel" ]] \
                        || fail "${caller} ${mode}: the arriving directory must keep exactly its own entries"
                    [[ "$(<"${fx_home}/${fx_top}/sentinel")" == "human" ]] || fail "${caller} ${mode}: the sentinel must keep its contents"
                    assert_contains "$fx_output" "$text" "${caller} ${mode}: the error must keep the original link text"
                    assert_recreate_line "${caller} ${mode}" "$text" "${fx_home}/${fx_top}"
                    ;;
                entry-link-fails)
                    [[ -L "${fx_home}/${fx_top}" && "$(readlink "${fx_home}/${fx_top}")" == "$text" ]] \
                        || fail "${caller}: the rollback must restore the original link"
                    assert_not_contains "$fx_output" "already removed" "${caller}: a restored link must not be reported as removed"
                    ;;
            esac
            [[ "$(home_entries_without_guard)" == "$home_entries" ]] \
                || fail "${caller} ${mode}: no other entry may be left in the home"
        done
    done
}

# Checks the recovery line that a failure prints once the fold link is removed:
# exactly one line whose two $'...' words decode, in bash and in zsh when it is
# installed, to the exact original link TEXT and link PATH bytes. The words are
# matched against the escape forms stow_prepare.pl writes before a shell sees
# them.
assert_recreate_line() {
    local context="$1"
    local text="$2"
    local link_path="$3"
    local problem

    problem="$(printf '%s' "$fx_output" | env -u BASH_ENV -u ENV python3 -I -c '
import os, re, shutil, subprocess, sys
text, path = os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2])
word = rb"\$\x27(?:[\x20-\x26\x28-\x5b\x5d-\x7e]|\\[nt\\\x27]|\\x[0-9a-f]{2})*\x27"
prefix = b"Error: recreate it once the path is free: ln -s -- "
lines = [line for line in sys.stdin.buffer.read().split(b"\n") if line.startswith(prefix)]
if len(lines) != 1:
    sys.exit("expected one recovery line, found %d" % len(lines))
match = re.fullmatch(b"(" + word + b") (" + word + b")", lines[0][len(prefix):])
if not match:
    sys.exit("malformed recovery line: %r" % lines[0])
shells = [["bash", "--norc", "--noprofile", "-c"]]
if shutil.which("zsh"):
    shells.append(["zsh", "-f", "-c"])
for shell in shells:
    for token, want in ((match.group(1), text), (match.group(2), path)):
        got = subprocess.run(shell + [b"printf %s " + token], capture_output=True, check=True).stdout
        if got != want:
            sys.exit("%s decodes %r to %r, expected %r" % (shell[0], token, got, want))
' "$text" "$link_path" 2>&1)" || fail "${context}: ${problem} (output: ${fx_output})"
}

test_prepare_reports_removed_link_after_replacement_race() {
    local caller
    local mode
    local weird
    local owner
    local text
    local link
    local before_owner
    local home_entries
    local expected_entries
    local fault_env
    local reason

    # Another process changes the replacement after the fold link was removed,
    # at each of the four checks that detect it. The helper must not claim the
    # link was left unchanged, must not clean up, and must print the link path
    # and its exact text (quote, backslash, tab, UTF-8, a non-UTF-8 byte and a
    # trailing newline) so it can be recreated; the caller stops before Stow.
    weird="o w'\\"$'\t\xc3\xa9\xff\n'
    for caller in import restow stow; do
        for mode in file-after-mkdir swap-before-open entry-changed moved-before-return; do
            fold_fixture "$caller"
            owner="${fx_repo}/owners/${weird}"
            mkdir -p "$owner"
            printf 'owner\n' > "${owner}/keep"
            text="../repo/owners/${weird}"
            link="${fx_home}/${fx_top}"
            ln -s "$text" "$link"
            [[ -d "$link" ]] || fail "${caller} ${mode}: precondition: the fold must resolve"
            before_owner="$(snapshot "${fx_repo}/owners")"
            home_entries="$(home_entries_without_guard)"
            fault_env=(PERL5OPT="-I${REPO_ROOT}/tests -MStowPrepareFault"
                DFT_PREPARE_FAULT="$mode" DFT_PREPARE_FAULT_NAME="$fx_top")
            fold_run "${fault_env[@]}"
            assert_stow_not_run "${caller} ${mode}"
            assert_not_contains "$fx_output" "left unchanged" "${caller} ${mode}: a removed link must not be reported as unchanged"
            assert_contains "$fx_output" "changed during replacement" "${caller} ${mode}: the concurrent change must be reported"
            assert_contains "$fx_output" "the directory symlink ${link} was already removed and was not restored" \
                "${caller} ${mode}: the error must say that the link is gone"
            assert_recreate_line "${caller} ${mode}" "$text" "$link"
            [[ "$(snapshot "${fx_repo}/owners")" == "$before_owner" ]] || fail "${caller} ${mode}: the owner source must stay unchanged"
            # Each mode must reach its own check.
            case "$mode" in
                file-after-mkdir) reason="${link} changed during replacement: the directory it just created is no longer there" ;;
                swap-before-open) reason="${link} changed during replacement: the entered directory is not the new one" ;;
                entry-changed) reason="${link}/keep changed during replacement: the new link was replaced or removed" ;;
                moved-before-return) reason="${link} changed during replacement: the completed directory is no longer there" ;;
            esac
            assert_contains "$fx_output" "Error: ${reason}; stopped before Stow" "${caller} ${mode}: the failing check must be named"
            # Whatever the other process left is kept as it is.
            expected_entries="$home_entries"
            case "$mode" in
                file-after-mkdir)
                    [[ -f "$link" && ! -L "$link" && "$(<"$link")" == "human" ]] \
                        || fail "${caller} ${mode}: the arriving file must stay"
                    ;;
                swap-before-open|moved-before-return)
                    [[ -d "$link" && ! -L "$link" && "$(cd "$link" && find . -mindepth 1 -print)" == "./sentinel" ]] \
                        || fail "${caller} ${mode}: the arriving directory must keep exactly its own entries"
                    [[ "$(<"${link}/sentinel")" == "human" ]] || fail "${caller} ${mode}: the sentinel must keep its contents"
                    [[ -d "${link}.moved" && ! -L "${link}.moved" ]] || fail "${caller} ${mode}: the moved replacement must stay"
                    if [[ "$mode" == swap-before-open ]]; then
                        [[ -z "$(cd "${link}.moved" && find . -mindepth 1 -print)" ]] \
                            || fail "${caller} ${mode}: nothing may be linked into the moved directory"
                    else
                        [[ "${link}.moved/keep" -ef "${owner}/keep" ]] || fail "${caller} ${mode}: the moved replacement must keep its links"
                    fi
                    expected_entries="$(printf '%s\n./%s.moved' "$home_entries" "$fx_top" | LC_ALL=C sort)"
                    ;;
                entry-changed)
                    [[ -d "$link" && ! -L "$link" && "$(readlink "${link}/keep")" == "human" ]] \
                        || fail "${caller} ${mode}: the changed entry must stay"
                    ;;
            esac
            [[ "$(home_entries_without_guard)" == "$expected_entries" ]] \
                || fail "${caller} ${mode}: no other entry may be added or removed in the home"
        done
    done
}

# The removed-link report covers only the window between unlink and a complete
# replacement: a preview, an unfold of an empty source and a restored rollback
# print no recovery line.
test_prepare_reports_no_removed_link_outside_the_window() {
    local caller
    local owner
    local text

    for caller in import restow stow; do
        fold_fixture "$caller"
        owner="${fx_repo}/owners/o/${fx_top}"
        mkdir -p "$owner"
        printf 'owner\n' > "${owner}/keep"
        text="$(repo_link "$owner")"
        ln -s "$text" "${fx_home}/${fx_top}"
        if [[ "$caller" != import ]]; then
            fx_output="$(with_test_home "$fx_home" bash "$ENVMAKER_SH" --yes --dry-run execstow "$caller" </dev/null 2>&1)" \
                || fail "${caller}: the preview must succeed (output: ${fx_output})"
            assert_contains "$fx_output" "Would unfold" "${caller}: the preview must report the unfold"
            [[ "$(readlink "${fx_home}/${fx_top}")" == "$text" ]] || fail "${caller}: the preview must keep the fold"
        fi

        # An empty source unfolds to an empty real directory.
        fold_fixture "$caller"
        owner="${fx_repo}/owners/empty/${fx_top}"
        mkdir -p "$owner"
        ln -s "$(repo_link "$owner")" "${fx_home}/${fx_top}"
        fold_run
        [[ $fx_status -eq 0 ]] || fail "${caller}: unfolding an empty source must succeed (output: ${fx_output})"
        assert_not_contains "$fx_output" "already removed" "${caller}: a complete replacement must not report a removed link"
        [[ -d "${fx_home}/${fx_top}" && ! -L "${fx_home}/${fx_top}" ]] || fail "${caller}: the empty fold must be unfolded"
        [[ "${fx_home}/${fx_top}/pkgfile" -ef "${fx_pkg}/${fx_top}/pkgfile" ]] || fail "${caller}: the package file must be linked"
    done
}

test_prepare_publishes_replacement_with_umask_mode() {
    local caller
    local mask
    local mode
    local owner
    local expected
    local actual
    local run

    # The replacement gets Stow's own directory mode (0777 minus the umask),
    # never the fold source's bits: a read-only source must not leave a
    # read-only home directory that Stow cannot add the current part's links to.
    for caller in import restow stow; do
        for mask in 022 077 002; do
            expected="$(printf '%o' "$((0777 & ~8#$mask))")"
            for mode in 755 555; do
                fold_fixture "$caller"
                fx_umask="$mask"
                owner="${fx_repo}/owners/o/${fx_top}"
                mkdir -p "$owner"
                printf 'owner\n' > "${owner}/keep"
                chmod "$mode" "$owner"
                ln -s "$(repo_link "$owner")" "${fx_home}/${fx_top}"
                # First run, a rerun on the same state, and a rerun after the
                # source became writable again.
                for run in first again source-fixed; do
                    if [[ "$run" == source-fixed ]]; then
                        chmod 755 "$owner"
                    fi
                    fold_run
                    [[ $fx_status -eq 0 ]] || { chmod 755 "$owner"; fail "${caller} umask ${mask} source ${mode} ${run}: the run must succeed (output: ${fx_output})"; }
                    [[ -d "${fx_home}/${fx_top}" && ! -L "${fx_home}/${fx_top}" ]] || fail "${caller}: the fold must be unfolded"
                    actual="$(python3 -I -c 'import os, stat, sys; print(format(stat.S_IMODE(os.lstat(sys.argv[1]).st_mode), "o"))' "${fx_home}/${fx_top}")"
                    [[ "$actual" == "$expected" ]] || { chmod 755 "$owner"; fail "${caller} umask ${mask} source ${mode} ${run}: the replacement must have mode ${expected}, not ${actual}"; }
                    [[ "${fx_home}/${fx_top}/keep" -ef "${owner}/keep" ]] || fail "${caller} ${run}: the owner's file must stay linked"
                    [[ "${fx_home}/${fx_top}/pkgfile" -ef "${fx_pkg}/${fx_top}/pkgfile" ]] || fail "${caller} umask ${mask} source ${mode} ${run}: the current part's new file must be linked"
                done
                chmod 755 "$owner"
            done
        done
    done
}

# --- Legacy ls/del link inventory --------------------------------------------
# Run this section alone with: bash tests/envmaker_regression.sh --section legacy-links
LEGACY_LINK_TESTS=(
    test_legacy_links_deep_selected_and_deselected
    test_legacy_links_dangling_folded_and_missing_checkout
    test_legacy_links_traversal_exclusions
    test_legacy_links_state_aliases_are_protected
    test_legacy_links_dangling_checkout_alias
    test_legacy_links_mounts_are_not_entered
    test_legacy_links_configured_paths_resolve_physically
    test_legacy_links_stow_and_scan_use_one_root
    test_legacy_links_dot_components_in_the_root_are_refused
    test_legacy_links_lookalike_directory_is_ordinary
    test_legacy_links_dotdot_in_link_text_is_not_resolved
    test_legacy_links_root_name_ending_in_newline
    test_legacy_links_completion_import_uses_the_same_root
    test_legacy_links_unentered_root_is_not_the_current_directory
    test_legacy_links_scan_refuses_another_resolved_root
    test_legacy_links_trace_errors_fail_the_scan
    test_legacy_links_directory_swapped_during_scan
    test_legacy_links_io_errors_fail_the_scan
    test_legacy_links_preview_and_newline_name
    test_legacy_links_scan_failure_and_ambiguous_root
    test_legacy_links_empty_scan_succeeds
    test_legacy_links_replaced_link_after_confirmation_stops
    test_legacy_links_replaced_parent_after_confirmation_stops
    test_legacy_links_unlink_error_stops_and_reports
    test_legacy_links_stack_ownership_refuses_override
)

# Runs envmaker with HOME and every XDG directory inside the fixture home.
legacy_envmaker() {
    local test_home="$1"
    shift
    HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" \
        XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb \
        bash "$ENVMAKER_SH" "$@"
}

# Runs envmaker with one one-shot fault from tests/LegacyLinksFault.pm loaded
# into every Perl process (only bin/legacy_links.pl reaches the fault).
legacy_envmaker_fault() {
    local fault="$1"
    shift
    DFT_TEST_FAULT="$fault" PERL5LIB="${REPO_ROOT}/tests" PERL5OPT=-MLegacyLinksFault legacy_envmaker "$@"
}

# A skipped test prints SKIP and the runner never reports it as PASS.
SKIPPED_TESTS=()
skip_test() {
    printf 'SKIP %s: %s\n' "${FUNCNAME[1]}" "$1"
    SKIPPED_TESTS+=("${FUNCNAME[1]}")
}

test_was_skipped() {
    local skipped_test
    for skipped_test in "${SKIPPED_TESTS[@]+"${SKIPPED_TESTS[@]}"}"; do
        [[ "$skipped_test" != "$1" ]] || return 0
    done
    return 1
}

assert_link_text() {
    local link_path="$1" expected="$2" message="$3" actual
    [[ -L "$link_path" ]] || fail "$message (not a symlink: $link_path)"
    actual=$(readlink "$link_path")
    [[ "$actual" == "$expected" ]] || fail "$message (link text $actual)"
}

assert_absent() {
    [[ ! -e "$1" && ! -L "$1" ]] || fail "$2 ($1 still exists)"
}

assert_file_content() {
    local file_path="$1" expected="$2" message="$3" actual
    [[ -f "$file_path" && ! -L "$file_path" ]] || fail "$message (not a regular file: $file_path)"
    actual=$(cat "$file_path")
    [[ "$actual" == "$expected" ]] || fail "$message (content $actual)"
}

# Exact ls output: the header, a blank line, then one path per line.
assert_ls_lists() {
    local test_home="$1" message="$2" output expected
    shift 2
    output=$(legacy_envmaker "$test_home" ls </dev/null)
    expected=$(printf 'Symlinks to dotfiles:\n\n'; printf '%s\n' "$@")
    [[ "$output" == "$expected" ]] || {
        printf 'ls output:\n%s\nexpected:\n%s\n' "$output" "$expected"
        fail "$message"
    }
}

test_legacy_links_deep_selected_and_deselected() {
    local tmpdir test_home dotfiles_dir deep mac output
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    # A part without a rule is never selected, whatever the host's OS category.
    mkdir -p "${dotfiles_dir}/common/app/.local/share/app/data" "${dotfiles_dir}/parts/deselected/group/mac" \
        "${tmpdir}/dotfiles-old" "${tmpdir}/elsewhere" "$test_home"
    printf 'deep\n' > "${dotfiles_dir}/common/app/.local/share/app/data/file"
    printf 'mac\n' > "${dotfiles_dir}/parts/deselected/group/mac/.macrc"
    printf 'old\n' > "${tmpdir}/dotfiles-old/.oldrc"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    legacy_envmaker "$test_home" --yes execstow stow >/dev/null </dev/null
    deep="${test_home}/.local/share/app/data/file"
    [[ -L "$deep" ]] || fail "execstow stow must create the deep link (five levels below HOME)"
    # A part that is not selected on this system, linked deep by an earlier selection.
    mkdir -p "${test_home}/.config/mac/a/b/c"
    mac="${test_home}/.config/mac/a/b/c/.macrc"
    ln -s "${dotfiles_dir}/parts/deselected/group/mac/.macrc" "$mac"
    ln -s "${tmpdir}/dotfiles-old/.oldrc" "${test_home}/.oldrc"
    ln -s "${tmpdir}/elsewhere/file" "${test_home}/.config/mac/a/b/c/.unrelated"
    printf 'plain\n' > "${test_home}/.config/mac/a/b/c/plain"

    # Stow writes a relative text that begins with one ".." per level.
    assert_link_text "$deep" ../../../../../dotfiles/common/app/.local/share/app/data/file \
        "Stow must write the deep link as a relative text with leading .. components"
    assert_ls_lists "$test_home" "ls must list deep selected and deselected links only" "$mac" "$deep"
    output=$(legacy_envmaker "$test_home" --yes --dry-run del </dev/null)
    assert_contains "$output" "Would remove 2 managed link(s)" "the preview must count both links"
    assert_contains "$output" "$deep" "the preview must list the deep link Stow created"
    [[ -L "$deep" && -L "$mac" ]] || fail "the preview must leave both links in place"
    output=$(legacy_envmaker "$test_home" --yes del </dev/null)
    assert_contains "$output" "Removed 2 managed link(s)." "del must report both removals"
    assert_absent "$deep" "del must remove the deep selected link"
    assert_absent "$mac" "del must remove the deselected link"
    assert_link_text "${test_home}/.oldrc" "${tmpdir}/dotfiles-old/.oldrc" "a same-prefix sibling root is not the dotfiles root"
    assert_link_text "${test_home}/.config/mac/a/b/c/.unrelated" "${tmpdir}/elsewhere/file" "unrelated links stay"
    assert_file_content "${test_home}/.config/mac/a/b/c/plain" plain "ordinary files stay"
    assert_file_content "${dotfiles_dir}/common/app/.local/share/app/data/file" deep "source files stay"
    assert_file_content "${dotfiles_dir}/parts/deselected/group/mac/.macrc" mac "deselected source files stay"
}

test_legacy_links_dangling_folded_and_missing_checkout() {
    local tmpdir test_home dotfiles_dir output
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/common/app/.config/folded" "${dotfiles_dir}/common/sh" "${tmpdir}/outside" \
        "${test_home}/.config"
    printf 'inside\n' > "${dotfiles_dir}/common/app/.config/folded/settings"
    printf 'outside\n' > "${tmpdir}/outside/profile"
    # A source entry that is itself a symlink resolving outside the root.
    ln -s "${tmpdir}/outside/profile" "${dotfiles_dir}/common/sh/.profile"
    write_dotfiles_config "$test_home" "$dotfiles_dir"

    ln -s "${dotfiles_dir}/common/app/.missingrc" "${test_home}/.missingrc"
    ln -s "../dotfiles/common/gone/dir/.gonerc" "${test_home}/.gonerc"
    # Relative dangling link: resolved against its own directory.
    ln -s "../../dotfiles/common/app/.config/folded" "${test_home}/.config/folded"
    ln -s "${dotfiles_dir}/common/sh/.profile" "${test_home}/.profile"
    # A hand-made link to the root itself counts, as it always did.
    ln -s "$dotfiles_dir" "${test_home}/.checkout-link"
    # A same-prefix sibling of the root does not.
    ln -s "${dotfiles_dir}-old" "${test_home}/.sibling-link"

    assert_ls_lists "$test_home" "ls must list dangling, folded, symlinked-source and root links" \
        "${test_home}/.checkout-link" "${test_home}/.config/folded" "${test_home}/.gonerc" \
        "${test_home}/.missingrc" "${test_home}/.profile"
    legacy_envmaker "$test_home" --yes del >/dev/null </dev/null
    assert_absent "${test_home}/.config/folded" "del must remove the folded directory link"
    assert_absent "${test_home}/.gonerc" "del must remove a link whose parent is missing"
    assert_absent "${test_home}/.missingrc" "del must remove a link whose file is missing"
    assert_absent "${test_home}/.profile" "del must remove a link to a symlinked source entry"
    assert_file_content "${dotfiles_dir}/common/app/.config/folded/settings" inside "the folded source directory stays"
    assert_file_content "${tmpdir}/outside/profile" outside "the symlinked source's target stays"
    assert_link_text "${dotfiles_dir}/common/sh/.profile" "${tmpdir}/outside/profile" "the source symlink stays"
    assert_absent "${test_home}/.checkout-link" "del must remove a link to the root itself"
    assert_link_text "${test_home}/.sibling-link" "${dotfiles_dir}-old" "a same-prefix sibling link stays"

    # The whole checkout is missing: links into the configured root still count.
    ln -s "${dotfiles_dir}/common/app/.apprc" "${test_home}/.apprc"
    mv "$dotfiles_dir" "${tmpdir}/moved-away"
    assert_ls_lists "$test_home" "ls must list links into a missing checkout" "${test_home}/.apprc"
    output=$(legacy_envmaker "$test_home" --yes del </dev/null)
    assert_contains "$output" "Removed 1 managed link(s)." "del must remove links into a missing checkout"
    assert_absent "${test_home}/.apprc" "del must remove the link into the missing checkout"
    assert_file_content "${tmpdir}/moved-away/common/app/.config/folded/settings" inside "the moved checkout stays"
}

test_legacy_links_traversal_exclusions() {
    local tmpdir test_home checkout output state_dir
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    # Checkout below HOME, configured through an alias under HOME.
    checkout="${test_home}/src/dotfiles"
    mkdir -p "${checkout}/common/bash" "${checkout}/common/vim" "${tmpdir}/outside-dir" \
        "${test_home}/.config/envmaker"
    printf 'bash\n' > "${checkout}/common/bash/.bashrc"
    printf 'vim\n' > "${checkout}/common/vim/.vimrc"
    ln -s ../vim/.vimrc "${checkout}/common/bash/.inner"
    ln -s src/dotfiles "${test_home}/dotfiles"
    # shellcheck disable=SC2016 # The config expands HOME when read.
    printf '%s\n' 'dotfiles_dir=$HOME/dotfiles' > "${test_home}/.config/envmaker/config"

    ln -s dotfiles/common/bash/.bashrc "${test_home}/.bashrc"
    ln -s src/dotfiles/common/vim/.vimrc "${test_home}/.vimrc"
    # envmaker's state directory, and lock and ownership file names.
    state_dir="${test_home}/.local/state/envmaker"
    mkdir -p "$state_dir"
    ln -s "${checkout}/common/vim/.vimrc" "${state_dir}/record"
    ln -s "${checkout}/common/vim/.vimrc" "${test_home}/.envmaker-owner.tmp123"
    # A directory symlink is not followed, so links behind it stay.
    ln -s "${checkout}/common/vim/.vimrc" "${tmpdir}/outside-dir/.behind"
    ln -s "${tmpdir}/outside-dir" "${test_home}/.linked-dir"

    assert_ls_lists "$test_home" "ls must skip the checkout, alias, state, ownership files and directory links" \
        "${test_home}/.bashrc" "${test_home}/.vimrc"
    output=$(legacy_envmaker "$test_home" --yes del </dev/null)
    assert_contains "$output" "Removed 2 managed link(s)." "del must remove exactly the two home links"
    assert_absent "${test_home}/.bashrc" "del must remove a link through the configured alias"
    assert_absent "${test_home}/.vimrc" "del must remove a link to the physical checkout"
    assert_link_text "${test_home}/dotfiles" src/dotfiles "the configured alias stays"
    assert_link_text "${checkout}/common/bash/.inner" ../vim/.vimrc "links inside the checkout stay"
    assert_file_content "${checkout}/common/bash/.bashrc" bash "checkout files stay"
    assert_link_text "${state_dir}/record" "${checkout}/common/vim/.vimrc" "the state directory is skipped"
    assert_link_text "${test_home}/.envmaker-owner.tmp123" "${checkout}/common/vim/.vimrc" "temporary ownership records are skipped"
    assert_link_text "${tmpdir}/outside-dir/.behind" "${checkout}/common/vim/.vimrc" "directory symlinks are not followed"
    assert_link_text "${test_home}/.linked-dir" "${tmpdir}/outside-dir" "the directory symlink itself stays"
    [[ -f "${test_home}/.envmaker-lock" && ! -L "${test_home}/.envmaker-lock" ]] ||
        fail "the target lock must survive del"
    [[ -f "${test_home}/.envmaker-owner.json" && ! -L "${test_home}/.envmaker-owner.json" ]] ||
        fail "the ownership record must survive del"
}

# Runs a command in an unprivileged bubblewrap sandbox with a minimal file
# system view: read-only /usr and /etc, its own /dev, /proc and /tmp, the
# read-only repository and the read-write fixture root, plus the extra mount
# arguments given before "--". No host /dev, /sys or /run is bound.
legacy_links_sandbox() {
    local link
    local -a arguments=(--unshare-user --unshare-pid --die-with-parent --ro-bind /usr /usr --ro-bind /etc /etc
        --proc /proc --dev /dev --tmpfs /tmp)
    for link in /bin /sbin /lib /lib64; do
        if [[ -L "$link" ]]; then
            arguments+=(--symlink "$(readlink "$link")" "$link")
        elif [[ -d "$link" ]]; then
            arguments+=(--ro-bind "$link" "$link")
        fi
    done
    arguments+=(--ro-bind "$REPO_ROOT" "$REPO_ROOT" --bind "$TEST_ROOT" "$TEST_ROOT")
    while [[ $# -gt 0 && "$1" != -- ]]; do
        arguments+=("$1")
        shift
    done
    shift
    bwrap "${arguments[@]}" -- "$@"
}

# Needs mounts inside HOME without touching the host: an unprivileged bubblewrap
# sandbox, else an unprivileged user and mount namespace. Where the host allows
# neither, the test is SKIP.
test_legacy_links_mounts_are_not_entered() {
    local tmpdir test_home dotfiles_dir script apply_home records output status=0 mode=""
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    apply_home="${tmpdir}/apply-home"
    mkdir -p "${dotfiles_dir}/common" "${test_home}/tmpfs-mount" "${test_home}/bind-mount" "${test_home}/self-bound" \
        "${tmpdir}/bind-source" "${apply_home}/sub"
    if command -v bwrap >/dev/null 2>&1 &&
        legacy_links_sandbox --bind "${tmpdir}/bind-source" "${test_home}/bind-mount" -- /usr/bin/true >/dev/null 2>&1; then
        mode=bwrap
    elif command -v unshare >/dev/null 2>&1 && unshare -r -m true >/dev/null 2>&1; then
        mode=unshare
    else
        skip_test "neither an unprivileged bubblewrap sandbox nor unshare -r -m is available"
        return 0
    fi
    write_dotfiles_config "$test_home" "$dotfiles_dir"
    ln -s "${dotfiles_dir}/common/.toprc" "${test_home}/.toprc"
    ln -s "${dotfiles_dir}/common/.boundrc" "${tmpdir}/bind-source/.boundrc"
    # Bound onto itself: same device and inode, only the mount differs.
    ln -s "${dotfiles_dir}/common/.selfrc" "${test_home}/self-bound/.selfrc"
    script="${tmpdir}/in_namespace.sh"
    cat > "$script" <<'SCRIPT'
set -euo pipefail
mode=$1 test_home=$2 dotfiles_dir=$3 envmaker=$4 bind_source=$5
if [[ "$mode" == unshare ]]; then
    mount -t tmpfs none "$test_home/tmpfs-mount"
    mount --bind "$bind_source" "$test_home/bind-mount"
    mount --bind "$test_home/self-bound" "$test_home/self-bound"
fi
ln -s "$dotfiles_dir/common/.mountedrc" "$test_home/tmpfs-mount/.mountedrc"
# Bind mounts keep the device number, so only the mount id can tell.
home_device=$(perl -e 'print +(stat $ARGV[0])[0]' "$test_home")
bind_device=$(perl -e 'print +(stat $ARGV[0])[0]' "$test_home/bind-mount")
self_device=$(perl -e 'print +(stat $ARGV[0])[0]' "$test_home/self-bound")
tmpfs_device=$(perl -e 'print +(stat $ARGV[0])[0]' "$test_home/tmpfs-mount")
[[ "$home_device" == "$bind_device" ]] || { echo 'bind mount changed the device'; exit 1; }
[[ "$home_device" == "$self_device" ]] || { echo 'self bind changed the device'; exit 1; }
[[ "$home_device" != "$tmpfs_device" ]] || { echo 'tmpfs kept the device'; exit 1; }
[[ -L "$test_home/bind-mount/.boundrc" ]] || { echo 'bind mount missing'; exit 1; }
export HOME=$test_home XDG_CONFIG_HOME=$test_home/.config XDG_STATE_HOME=$test_home/.local/state
listing=$(bash "$envmaker" ls)
expected=$(printf 'Symlinks to dotfiles:\n\n%s\n' "$test_home/.toprc")
[[ "$listing" == "$expected" ]] || { printf 'ls listed mounted links:\n%s\n' "$listing"; exit 1; }
bash "$envmaker" --yes del
[[ -L "$test_home/tmpfs-mount/.mountedrc" ]] || { echo 'link on the tmpfs mount removed'; exit 1; }
[[ -L "$test_home/bind-mount/.boundrc" ]] || { echo 'link in the bind mount removed'; exit 1; }
[[ -L "$test_home/self-bound/.selfrc" ]] || { echo 'link in the self bind removed'; exit 1; }
[[ ! -L "$test_home/.toprc" ]] || { echo 'home link kept'; exit 1; }
SCRIPT
    if [[ "$mode" == bwrap ]]; then
        legacy_links_sandbox --bind "${tmpdir}/bind-source" "${test_home}/bind-mount" --tmpfs "${test_home}/tmpfs-mount" \
            --bind "${test_home}/self-bound" "${test_home}/self-bound" -- \
            /usr/bin/bash "$script" bwrap "$test_home" "$dotfiles_dir" "$ENVMAKER_SH" "${tmpdir}/bind-source" </dev/null ||
            fail "ls and del must not enter a tmpfs, bind or self-bind mount (bubblewrap)"
    else
        unshare -r -m bash "$script" unshare "$test_home" "$dotfiles_dir" "$ENVMAKER_SH" "${tmpdir}/bind-source" </dev/null ||
            fail "ls and del must not enter a tmpfs, bind or self-bind mount (unshare)"
    fi
    assert_link_text "${tmpdir}/bind-source/.boundrc" "${dotfiles_dir}/common/.boundrc" "the bind-mounted link stays"
    assert_link_text "${test_home}/self-bound/.selfrc" "${dotfiles_dir}/common/.selfrc" "the self-bound link stays"

    # Apply time: the scan sees a plain directory; at unlink time the same
    # directory is a mount (bound onto itself), so the unlink boundary refuses it.
    ln -s "${dotfiles_dir}/common/a" "${apply_home}/.a"
    ln -s "${dotfiles_dir}/common/b" "${apply_home}/sub/.b"
    records="${tmpdir}/records"
    XDG_STATE_HOME="${apply_home}/.local/state" perl "${REPO_ROOT}/bin/legacy_links.pl" scan "$apply_home" "$dotfiles_dir" \
        "$dotfiles_dir" > "$records" || fail "the apply-time scan must succeed"
    script="${tmpdir}/apply_in_namespace.sh"
    cat > "$script" <<'SCRIPT'
set -euo pipefail
mode=$1 apply_home=$2 helper=$3 records=$4
[[ "$mode" != unshare ]] || mount --bind "$apply_home/sub" "$apply_home/sub"
XDG_STATE_HOME="$apply_home/.local/state" perl "$helper" unlink "$apply_home" "$records"
SCRIPT
    if [[ "$mode" == bwrap ]]; then
        output=$(legacy_links_sandbox --bind "${apply_home}/sub" "${apply_home}/sub" -- \
            /usr/bin/bash "$script" bwrap "$apply_home" "${REPO_ROOT}/bin/legacy_links.pl" "$records" </dev/null 2>&1) || status=$?
    else
        output=$(unshare -r -m bash "$script" unshare "$apply_home" "${REPO_ROOT}/bin/legacy_links.pl" "$records" </dev/null 2>&1) ||
            status=$?
    fi
    [[ $status -eq 4 ]] || fail "unlink must stop with 4 when a parent became a mount (got $status): $output"
    assert_contains "$output" "del stopped at ${apply_home}/sub/.b: parent component sub is a mount point" \
        "unlink must name the mounted parent"
    assert_absent "${apply_home}/.a" "the link before the mounted parent is removed"
    assert_link_text "${apply_home}/sub/.b" "${dotfiles_dir}/common/b" "the link under the mounted parent stays"
    printf 'mount case ran with %s\n' "$mode"
}

# Runs envmaker with a chosen XDG_STATE_HOME.
legacy_envmaker_state() {
    local test_home="$1" state_home="$2"
    shift 2
    HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$state_home" \
        XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb \
        bash "$ENVMAKER_SH" "$@"
}

test_legacy_links_state_aliases_are_protected() {
    local tmpdir test_home dotfiles_dir state_home protected protected_text output expected variant
    # entry: the state entry itself is a symlink into the checkout.
    # home: XDG_STATE_HOME is an alias into the checkout.
    for variant in entry home; do
        tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
        test_home="${tmpdir}/home"
        dotfiles_dir="${tmpdir}/dotfiles"
        mkdir -p "${dotfiles_dir}/common" "${dotfiles_dir}/state/envmaker" "${test_home}/.local/state"
        write_dotfiles_config "$test_home" "$dotfiles_dir"
        ln -s "${dotfiles_dir}/common/.toprc" "${test_home}/.toprc"
        if [[ "$variant" == entry ]]; then
            state_home="${test_home}/.local/state"
            protected="${state_home}/envmaker"
            protected_text="${dotfiles_dir}/state/envmaker"
        else
            state_home="${test_home}/.state-alias"
            protected="$state_home"
            protected_text="${dotfiles_dir}/state"
        fi
        ln -s "$protected_text" "$protected"

        output=$(legacy_envmaker_state "$test_home" "$state_home" ls </dev/null)
        expected=$(printf 'Symlinks to dotfiles:\n\n%s\n' "${test_home}/.toprc")
        [[ "$output" == "$expected" ]] || fail "ls must not list the configured state path ($variant): $output"
        output=$(legacy_envmaker_state "$test_home" "$state_home" --yes --dry-run del </dev/null)
        assert_contains "$output" "Would remove 1 managed link(s)" "the preview must leave out the state path ($variant)"
        assert_not_contains "$output" "$protected" "the preview must not list the state path ($variant)"
        output=$(legacy_envmaker_state "$test_home" "$state_home" --yes del </dev/null)
        assert_contains "$output" "Removed 1 managed link(s)." "del must remove only the home link ($variant)"
        assert_link_text "$protected" "$protected_text" "del must keep the configured state path ($variant)"
        assert_absent "${test_home}/.toprc" "del must remove the home link ($variant)"
    done

    # Lock and ownership record names that are symlinks are never listed. The
    # target guard refuses every guarded entry for them (including stack
    # detection), so only the unguarded legacy ls with --dotfiles-dir reaches
    # the walk here.
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/common" "$test_home"
    ln -s "${dotfiles_dir}/common/lock" "${test_home}/.envmaker-lock"
    ln -s "${dotfiles_dir}/common/owner" "${test_home}/.envmaker-owner.json"
    ln -s "${dotfiles_dir}/common/.toprc" "${test_home}/.toprc"
    output=$(legacy_envmaker "$test_home" --dotfiles-dir "$dotfiles_dir" ls </dev/null)
    expected=$(printf 'Symlinks to dotfiles:\n\n%s\n' "${test_home}/.toprc")
    [[ "$output" == "$expected" ]] || fail "ls must not list the lock or ownership record: $output"
    output=$(legacy_envmaker "$test_home" --yes --dotfiles-dir "$dotfiles_dir" del </dev/null 2>&1) &&
        fail "del must be refused while the lock is a symlink"
    assert_contains "$output" "Target lock must be a regular file" "the guard must refuse a symlinked lock"
    assert_link_text "${test_home}/.envmaker-lock" "${dotfiles_dir}/common/lock" "the lock symlink stays"
}

test_legacy_links_dangling_checkout_alias() {
    local tmpdir test_home checkout output
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    checkout="${test_home}/src/dotfiles"
    mkdir -p "${checkout}/common/bash" "${checkout}/common/vim" "${test_home}/.config/envmaker"
    printf 'bash\n' > "${checkout}/common/bash/.bashrc"
    printf 'vim\n' > "${checkout}/common/vim/.vimrc"
    ln -s src/dotfiles "${test_home}/dotfiles"
    # shellcheck disable=SC2016 # The config expands HOME when read.
    printf '%s\n' 'dotfiles_dir=$HOME/dotfiles' > "${test_home}/.config/envmaker/config"
    ln -s dotfiles/common/bash/.bashrc "${test_home}/.bashrc"
    ln -s src/dotfiles/common/vim/.vimrc "${test_home}/.vimrc"
    # A link to the configured spelling of the root counts too.
    ln -s dotfiles "${test_home}/.root-link"

    assert_ls_lists "$test_home" "ls must list links through the live alias" \
        "${test_home}/.bashrc" "${test_home}/.root-link" "${test_home}/.vimrc"
    # The checkout moves away; the configured alias now dangles.
    mv "${test_home}/src" "${tmpdir}/moved-src"
    assert_ls_lists "$test_home" "ls must still list links through a dangling alias" \
        "${test_home}/.bashrc" "${test_home}/.root-link" "${test_home}/.vimrc"
    output=$(legacy_envmaker "$test_home" --yes --dry-run del </dev/null)
    assert_contains "$output" "Would remove 3 managed link(s)" "the preview must count the stale links"
    output=$(legacy_envmaker "$test_home" --yes del </dev/null)
    assert_contains "$output" "Removed 3 managed link(s)." "del must remove the stale links"
    assert_absent "${test_home}/.bashrc" "del must remove a stale link through the alias"
    assert_absent "${test_home}/.vimrc" "del must remove a stale link to the physical checkout"
    assert_absent "${test_home}/.root-link" "del must remove a stale link to the configured root"
    assert_link_text "${test_home}/dotfiles" src/dotfiles "the dangling configured alias stays"
    assert_file_content "${tmpdir}/moved-src/dotfiles/common/bash/.bashrc" bash "the moved checkout stays"
}

# A state path with a symlink followed by "..": the kernel resolves ".."
# against the symlink's target, lexical normalization would not. The root is
# plain; HOME/dotfiles is another directory that only resembles it.
test_legacy_links_configured_paths_resolve_physically() {
    local tmpdir test_home output expected
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    mkdir -p "${test_home}/physical/branch" "${test_home}/physical/dotfiles/common" "${test_home}/physical/state" \
        "${test_home}/physical/dotfiles/state-target" \
        "${test_home}/dotfiles/common" "${test_home}/state" "${test_home}/.config/envmaker"
    ln -s physical/branch "${test_home}/redirect"
    # shellcheck disable=SC2016 # The config expands HOME when read.
    printf '%s\n' 'dotfiles_dir=$HOME/physical/dotfiles' > "${test_home}/.config/envmaker/config"
    # envmaker's state as the target guard resolves it, and a lexical look-alike.
    ln -s ../dotfiles/state-target "${test_home}/physical/state/envmaker"
    ln -s ../physical/dotfiles/state-target "${test_home}/state/envmaker"
    ln -s physical/dotfiles/common/a "${test_home}/.physical-link"
    ln -s dotfiles/common/b "${test_home}/.lexical-link"

    output=$(legacy_envmaker_state "$test_home" "${test_home}/redirect/../state" ls </dev/null)
    expected=$(printf 'Symlinks to dotfiles:\n\n'; printf '%s\n' "${test_home}/.physical-link" "${test_home}/state/envmaker")
    [[ "$output" == "$expected" ]] || fail "ls must resolve the state path physically: $output"
    output=$(legacy_envmaker_state "$test_home" "${test_home}/redirect/../state" --yes --dry-run del </dev/null)
    assert_contains "$output" "Would remove 2 managed link(s)" "the preview must use the same list"
    assert_not_contains "$output" "${test_home}/physical/state/envmaker" "the preview must not list the real state path"
    output=$(legacy_envmaker_state "$test_home" "${test_home}/redirect/../state" --yes del </dev/null)
    assert_contains "$output" "Removed 2 managed link(s)." "del must remove the two links"
    assert_link_text "${test_home}/physical/state/envmaker" ../dotfiles/state-target "the real state path stays"
    assert_link_text "${test_home}/redirect" physical/branch "the symlink on the state path stays"
    assert_absent "${test_home}/.physical-link" "del must remove the link into the checkout"
    assert_absent "${test_home}/state/envmaker" "del must remove the lexical look-alike of the state path"
    assert_link_text "${test_home}/.lexical-link" dotfiles/common/b "a link into the look-alike of the root stays"
}

# A checkout with one stowable file that names it, and two symlinks deep
# inside its own tree (relative, and absolute by the given spelling) that no
# command may ever list.
legacy_one_root_checkout() {
    local checkout="$1" label="$2"
    mkdir -p "${checkout}/common/app" "${checkout}/parts" "${checkout}/notes/a/b/c/d"
    printf '%s\n' "$label" > "${checkout}/common/app/.proof"
    printf 'kept\n' > "${checkout}/notes/a/b/c/d/document"
    ln -s document "${checkout}/notes/a/b/c/d/current"
    ln -s "${checkout}/notes/a/b/c/d/document" "${checkout}/notes/a/b/c/d/absolute"
}

# Runs a command from RUN_DIR with the fixture home and a CDPATH that names a
# directory of decoys.
legacy_run_from() {
    local run_dir="$1" test_home="$2"
    shift 2
    (
        cd "$run_dir"
        with_test_home "$test_home" env CDPATH="${test_home}/search" "$@"
    )
}

legacy_envmaker_from() {
    local run_dir="$1" test_home="$2"
    shift 2
    legacy_run_from "$run_dir" "$test_home" bash "$ENVMAKER_SH" "$@"
}

# ls, the del preview and del must each refuse a root spelled with "." or
# "..": exit status 3, the refusal message, no output (on either stream) that
# lists or counts a link, and every KEPT link (one path per line) still in
# place. The remaining arguments are the root options (none when the config
# names the root).
assert_dot_root_refused() {
    local run_dir="$1" test_home="$2" label="$3" kept="$4" command output status link marker
    shift 4
    for command in ls "--yes --dry-run del" "--yes del"; do
        status=0
        # shellcheck disable=SC2086 # The command is a fixed word list.
        output=$(legacy_envmaker_from "$run_dir" "$test_home" "$@" $command </dev/null 2>&1) || status=$?
        [[ $status -eq 3 ]] || fail "${command} must refuse the root with status 3 (${label}, got ${status}): ${output}"
        assert_contains "$output" "Refusing the dotfiles root" "${command} must say that it refuses the root (${label})"
        assert_contains "$output" "Configure the plain path" "${command} must ask for the plain path (${label})"
        for marker in "Symlinks to dotfiles" "Links to remove" "Would remove" "Removed" "Unlinked" "No links managed" \
            "ncomplete scan"; do
            assert_not_contains "$output" "$marker" "${command} must not report a scan result (${label})"
        done
        while IFS= read -r link; do
            [[ -n "$link" ]] || continue
            [[ -L "$link" ]] || fail "${command} must leave ${link} in place (${label})"
            assert_not_contains "$output" "$link" "${command} must not list ${link} (${label})"
        done <<< "$kept"
    done
    status=0
    output=$(legacy_envmaker_from "$run_dir" "$test_home" "$@" ls </dev/null 2>/dev/null) || status=$?
    [[ $status -eq 3 && -z "$output" ]] || fail "a refused ls must print nothing on stdout (${label}, status ${status}): ${output}"
}

# ls, the del preview and del must each stop at links whose text has ".."
# after a named component: exit status 5, the report with the count and one
# "path -> text" line per UNCLASSIFIED link (one path per line), no output (on
# either stream) that lists or counts a link, no sign that anything was
# inspected, and every KEPT link (one path per line) still in place and not
# named unless it is one of the unclassified links.
assert_unclassified_refused() {
    local test_home="$1" label="$2" kept="$3" unclassified="$4" command output status link marker text count=0
    while IFS= read -r link; do
        [[ -z "$link" ]] || count=$((count + 1))
    done <<< "$unclassified"
    for command in ls "--yes --dry-run del" "--yes del"; do
        status=0
        # shellcheck disable=SC2086 # The command is a fixed word list.
        output=$(legacy_envmaker "$test_home" $command </dev/null 2>&1) || status=$?
        [[ $status -eq 5 ]] || fail "${command} must stop with status 5 at an unclassified link (${label}, got ${status}): ${output}"
        assert_contains "$output" "${count} link(s) below ${test_home} could not be classified; no link was listed or changed:" \
            "${command} must report the unclassified links (${label})"
        assert_contains "$output" "Check each link by hand" "${command} must say what to do (${label})"
        for marker in "Symlinks to dotfiles" "Links to remove" "Would remove" "Removed" "Unlinked" "No links managed" \
            "ncomplete scan" "Permission denied" "cannot inspect" "cannot resolve"; do
            assert_not_contains "$output" "$marker" "${command} must not report a scan result or an inspection (${label})"
        done
        while IFS= read -r link; do
            [[ -n "$link" ]] || continue
            [[ -L "$link" ]] || fail "${command} must leave the unclassified link ${link} in place (${label})"
            text=$(readlink "$link")
            assert_contains "$output" "  ${link} -> ${text}"$'\n' "${command} must name ${link} and its text (${label})"
        done <<< "$unclassified"
        while IFS= read -r link; do
            [[ -n "$link" ]] || continue
            [[ -L "$link" ]] || fail "${command} must leave ${link} in place (${label})"
            assert_not_contains "$output" "  ${link} -> " "${command} must not name the classified link ${link} (${label})"
        done <<< "$kept"
    done
    status=0
    output=$(legacy_envmaker "$test_home" ls </dev/null 2>/dev/null) || status=$?
    [[ $status -eq 5 && -z "$output" ]] || fail "a refused ls must print nothing on stdout (${label}, status ${status}): ${output}"
}

# Discovery, Stow and the scan share one root. Every variant offers a second
# reading of the path that names a decoy: a logical cd through ".." after a
# symlink, or a CDPATH entry for a relative path. Discovery and Stow use the
# directory the kernel reaches from the path as written. ls and del refuse a
# spelling with ".." and work with the plain path of that same directory.
test_legacy_links_stow_and_scan_use_one_root() {
    local tmpdir test_home real_home run_dir variant used used_physical decoy output
    local -a root_option
    for variant in direct alias dotdot dotdot-config dotdot-home-link relative relative-config; do
        tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
        test_home="${tmpdir}/home"
        real_home=$test_home
        run_dir="${tmpdir}/invocation"
        mkdir -p "${test_home}/search" "${test_home}/.config/envmaker" "$run_dir"
        if [[ "$variant" == dotdot-home-link ]]; then
            # HOME itself is reached through a symlink, so the spelling of the
            # decoy is not its physical path: only its identity can match.
            ln -s home "${tmpdir}/home-link"
            test_home="${tmpdir}/home-link"
        fi
        used="${test_home}/src/dotfiles"
        used_physical=""
        decoy="${test_home}/search/dotfiles"
        root_option=()
        case "$variant" in
            direct)
                root_option=(--dotfiles-dir "$used")
                ;;
            alias)
                mkdir -p "${test_home}/src"
                ln -s src/dotfiles "${test_home}/dotfiles"
                # shellcheck disable=SC2016 # The config expands HOME when read.
                write_dotfiles_config "$test_home" '$HOME/dotfiles'
                ;;
            dotdot | dotdot-config | dotdot-home-link)
                # The kernel reads redirect/.. as HOME/physical; a logical cd reads it as HOME.
                used="${test_home}/physical/dotfiles"
                used_physical="${real_home}/physical/dotfiles"
                decoy="${test_home}/dotfiles"
                mkdir -p "${test_home}/physical/branch"
                ln -s physical/branch "${test_home}/redirect"
                if [[ "$variant" == dotdot ]]; then
                    root_option=(--dotfiles-dir "${test_home}/redirect/../dotfiles")
                else
                    # shellcheck disable=SC2016 # The config expands HOME when read.
                    write_dotfiles_config "$test_home" '$HOME/redirect/../dotfiles'
                fi
                ;;
            relative | relative-config)
                # A relative path belongs to the current directory, never to CDPATH.
                used="${run_dir}/dotfiles"
                if [[ "$variant" == relative ]]; then
                    root_option=(--dotfiles-dir dotfiles)
                else
                    write_dotfiles_config "$test_home" dotfiles
                fi
                ;;
        esac
        legacy_one_root_checkout "$used" used
        legacy_one_root_checkout "$decoy" decoy

        output=$(legacy_envmaker_from "$run_dir" "$test_home" ${root_option[@]+"${root_option[@]}"} listdirs </dev/null)
        assert_contains "$output" "${used_physical:-$used}/common" "listdirs must use the kernel's reading of the root ($variant)"
        assert_not_contains "$output" "${decoy}/common" "listdirs must not use the decoy ($variant)"
        legacy_envmaker_from "$run_dir" "$test_home" ${root_option[@]+"${root_option[@]}"} --yes execstow stow >/dev/null </dev/null
        assert_file_content "${used}/common/app/.proof" used "the fixture names its checkouts ($variant)"
        [[ -L "${test_home}/.proof" && "${test_home}/.proof" -ef "${used}/common/app/.proof" ]] ||
            fail "execstow must link from the kernel's reading of the root ($variant)"

        if [[ "$variant" == dotdot* ]]; then
            assert_dot_root_refused "$run_dir" "$test_home" "$variant" "${test_home}/.proof" \
                ${root_option[@]+"${root_option[@]}"}
            # The plain path of the same directory (below a symlinked HOME once).
            root_option=(--dotfiles-dir "$used")
        fi
        output=$(legacy_envmaker_from "$run_dir" "$test_home" ${root_option[@]+"${root_option[@]}"} ls </dev/null)
        [[ "$output" == "$(printf 'Symlinks to dotfiles:\n\n%s\n' "${test_home}/.proof")" ]] ||
            fail "ls must list the link Stow created and nothing inside a checkout ($variant): $output"
        output=$(legacy_envmaker_from "$run_dir" "$test_home" ${root_option[@]+"${root_option[@]}"} --yes --dry-run del </dev/null)
        assert_contains "$output" "Would remove 1 managed link(s)" "the preview must count the link Stow created ($variant)"
        assert_not_contains "$output" "/notes/" "the preview must not list a link inside a checkout ($variant)"
        [[ -L "${test_home}/.proof" ]] || fail "the preview must leave the link in place ($variant)"
        output=$(legacy_envmaker_from "$run_dir" "$test_home" ${root_option[@]+"${root_option[@]}"} --yes del </dev/null)
        assert_contains "$output" "Removed 1 managed link(s)." "del must remove the link Stow created ($variant)"
        assert_absent "${test_home}/.proof" "del must remove the link Stow created ($variant)"
        assert_link_text "${used}/notes/a/b/c/d/current" document "a link inside the checkout stays ($variant)"
        assert_link_text "${decoy}/notes/a/b/c/d/current" document "a link inside the decoy stays ($variant)"
        assert_link_text "${used}/notes/a/b/c/d/absolute" "${used}/notes/a/b/c/d/document" \
            "an absolute link inside the checkout stays ($variant)"
        assert_link_text "${decoy}/notes/a/b/c/d/absolute" "${decoy}/notes/a/b/c/d/document" \
            "an absolute link inside the decoy stays ($variant)"
        assert_file_content "${used}/common/app/.proof" used "the checkout's files stay ($variant)"
        assert_file_content "${decoy}/common/app/.proof" decoy "the decoy's files stay ($variant)"
    done
}

# A root spelled with "." or ".." is refused by ls, the del preview and del
# before anything in HOME is read: the unreadable directory in HOME would make
# any walk stop with status 2. Rows: where the spelling comes from, the
# spelling, and the directory the command runs in. Discovery keeps accepting
# these spellings and uses the kernel's reading. HOME is also reached through a
# symlink once.
test_legacy_links_dot_components_in_the_root_are_refused() {
    local tmpdir test_home real_home variant checkout row origin spelling run_dir output kept status
    local -a root_option
    for variant in plain home-link; do
        tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
        real_home="${tmpdir}/home"
        test_home=$real_home
        mkdir -p "${real_home}/physical/branch" "${real_home}/unreadable" "${real_home}/deep/a/b"
        if [[ "$variant" == home-link ]]; then
            ln -s home "${tmpdir}/home-link"
            test_home="${tmpdir}/home-link"
        fi
        ln -s physical/branch "${test_home}/redirect"
        checkout="${test_home}/physical/share"
        legacy_one_root_checkout "$checkout" used
        # What "redirect/../share" names when ".." is removed as text.
        legacy_one_root_checkout "${test_home}/share" decoy
        ln -s "${checkout}/common/app/.proof" "${test_home}/.owned"
        ln -s "${test_home}/share/common/app/.proof" "${test_home}/.lookalike"
        ln -s "${test_home}/redirect/../share/common/app/.proof" "${test_home}/deep/a/b/spelled"
        kept=$(printf '%s\n' "${test_home}/.owned" "${test_home}/.lookalike" "${test_home}/deep/a/b/spelled")
        # Root can read a mode-000 directory; the refusals are still checked then.
        [[ $EUID -eq 0 ]] || chmod 000 "${real_home}/unreadable"
        status=0
        (
            # shellcheck disable=SC2016,SC2088 # envmaker expands HOME and the home prefix itself.
            for row in \
                "option|${test_home}/redirect/../share|${tmpdir}" \
                'config|$HOME/redirect/../share|'"${tmpdir}" \
                "option|${test_home}/physical/branch/../share|${tmpdir}" \
                "config|~/physical/./share|${tmpdir}" \
                "option|~/redirect/../share|${tmpdir}" \
                "option|${checkout}/.|${tmpdir}" \
                "option|${checkout}/common/..|${tmpdir}" \
                "option|.|${checkout}" \
                "option|./share|${test_home}/physical" \
                "option|../share|${test_home}/physical/branch" \
                "config|../share|${test_home}/physical/branch" \
                "option|..|${checkout}/common" \
                "config|share/.|${test_home}/physical"; do
                IFS='|' read -r origin spelling run_dir <<< "$row"
                root_option=()
                # A config row replaces the config; an option row overrides it.
                if [[ "$origin" == config ]]; then
                    write_dotfiles_config "$test_home" "$spelling"
                else
                    root_option=(--dotfiles-dir "$spelling")
                fi
                output=$(legacy_envmaker_from "$run_dir" "$test_home" ${root_option[@]+"${root_option[@]}"} listdirs </dev/null)
                assert_contains "$output" "${real_home}/physical/share/common" \
                    "listdirs must keep using the kernel's reading (${variant}, ${origin} ${spelling})"
                assert_not_contains "$output" "${real_home}/share/common" \
                    "listdirs must not use the look-alike (${variant}, ${origin} ${spelling})"
                assert_dot_root_refused "$run_dir" "$test_home" "${variant}, ${origin} ${spelling}" "$kept" \
                    ${root_option[@]+"${root_option[@]}"}
            done
        ) || status=$?
        chmod 755 "${real_home}/unreadable"
        [[ $status -eq 0 ]] || exit "$status"

        # The plain path of the same directory is accepted. The link whose own
        # text goes through "redirect/.." cannot be classified and stops the
        # scan until it is removed by hand.
        write_dotfiles_config "$test_home" "$checkout"
        assert_unclassified_refused "$test_home" "plain root, $variant" \
            "$(printf '%s\n' "${test_home}/.owned" "${test_home}/.lookalike")" "${test_home}/deep/a/b/spelled"
        rm "${test_home}/deep/a/b/spelled"
        assert_ls_lists "$test_home" "ls must accept the plain path ($variant)" "${test_home}/.owned"
        output=$(legacy_envmaker "$test_home" --yes del </dev/null)
        assert_contains "$output" "Removed 1 managed link(s)." "del must accept the plain path ($variant)"
        assert_absent "${test_home}/.owned" "del must remove the link into the checkout ($variant)"
        assert_link_text "${test_home}/.lookalike" "${test_home}/share/common/app/.proof" "a link into the look-alike stays ($variant)"
        assert_link_text "${checkout}/notes/a/b/c/d/current" document "a link inside the checkout stays ($variant)"
        assert_link_text "${test_home}/share/notes/a/b/c/d/current" document "a link inside the look-alike stays ($variant)"
    done
}

# The directory that a ".." spelling of the root resembles as text is an
# ordinary HOME directory. It is walked, the links Stow made deep inside it are
# found, and links that name that directory stay, wherever they sit. Links
# whose text names the checkout count wherever they sit. Links whose text goes
# through "redirect/.." cannot be classified: they stop ls and del until they
# are removed by hand. HOME is also reached through a symlink once.
test_legacy_links_lookalike_directory_is_ordinary() {
    local tmpdir test_home real_home variant checkout lookalike nested deep top output name unclassified
    for variant in plain home-link; do
        tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
        real_home="${tmpdir}/home"
        test_home=$real_home
        mkdir -p "${real_home}/physical/branch" "${real_home}/share/app/data/nested"
        if [[ "$variant" == home-link ]]; then
            ln -s home "${tmpdir}/home-link"
            test_home="${tmpdir}/home-link"
        fi
        ln -s physical/branch "${test_home}/redirect"
        # The kernel reads redirect/.. as HOME/physical; as text it reads as HOME.
        checkout="${test_home}/physical/share"
        lookalike="${test_home}/share"
        nested="${lookalike}/app/data/nested"
        mkdir -p "${checkout}/common/app/share/app/data/deep" "${checkout}/parts"
        printf 'top\n' > "${checkout}/common/app/.top"
        printf 'deep\n' > "${checkout}/common/app/share/app/data/deep/tracked"
        printf 'ordinary\n' > "${lookalike}/ordinary"
        # Links that name the look-alike: its own, deep inside it, and from outside.
        ln -s ordinary "${lookalike}/own"
        ln -s "${lookalike}/ordinary" "${nested}/ordinary-inside"
        ln -s "${lookalike}/ordinary" "${test_home}/.ordinary-outside"
        ln -s "${lookalike}/stale" "${test_home}/.stale-in-lookalike"
        # Links into the checkout by its plain path, absolute and relative
        # (live and stale), from inside the look-alike.
        ln -s "${checkout}/common/app/.top" "${nested}/physical-control"
        ln -s ../../../../physical/share/common/app/.top "${nested}/relative-control"
        ln -s ../../../../physical/share/deleted/subdir/missing "${nested}/relative-stale"
        # Links into the checkout through redirect/.., inside the look-alike
        # and at the top of HOME.
        ln -s "${test_home}/redirect/../share/common/app/.top" "${test_home}/.spelled-control"
        ln -s "${test_home}/redirect/../share" "${nested}/absolute-root"
        ln -s "${test_home}/redirect/../share/common/app/.top" "${nested}/absolute-item"
        ln -s ../../../../redirect/../share/common/app/.top "${nested}/relative-item"
        ln -s "${test_home}/redirect/../share/deleted/subdir/missing" "${nested}/dangling-item"
        [[ "${nested}/absolute-root" -ef "$checkout" && "${nested}/relative-item" -ef "${checkout}/common/app/.top" &&
            "${nested}/absolute-item" -ef "${checkout}/common/app/.top" && "${test_home}/.ordinary-outside" -ef "${lookalike}/ordinary" &&
            "${nested}/relative-control" -ef "${checkout}/common/app/.top" ]] ||
            fail "the fixture's links must reach the checkout and the look-alike as described ($variant)"
        unclassified=$(printf '%s\n' "${test_home}/.spelled-control" "${nested}/absolute-root" "${nested}/absolute-item" \
            "${nested}/relative-item" "${nested}/dangling-item")

        # Stow accepts the ".." spelling and links from the kernel's reading of it.
        # shellcheck disable=SC2016 # The config expands HOME when read.
        write_dotfiles_config "$test_home" '$HOME/redirect/../share'
        legacy_envmaker "$test_home" --yes execstow stow >/dev/null </dev/null
        deep="${lookalike}/app/data/deep/tracked"
        top="${test_home}/.top"
        [[ -L "$top" && "$top" -ef "${checkout}/common/app/.top" ]] || fail "Stow must link the top-level file ($variant)"
        [[ -L "$deep" && "$deep" -ef "${checkout}/common/app/share/app/data/deep/tracked" ]] ||
            fail "Stow must link the deep file inside the look-alike directory ($variant)"
        assert_dot_root_refused "$tmpdir" "$test_home" "$variant" \
            "$(printf '%s\n' "$top" "$deep" "${nested}/physical-control" "${nested}/absolute-item" "${test_home}/.ordinary-outside")"

        # The plain root: the five links through redirect/.. stop every command.
        write_dotfiles_config "$test_home" "$checkout"
        assert_unclassified_refused "$test_home" "plain root, $variant" \
            "$(printf '%s\n' "$top" "$deep" "${nested}/physical-control" "${nested}/relative-control" "${nested}/relative-stale" \
                "${lookalike}/own" "${nested}/ordinary-inside" "${test_home}/.ordinary-outside" "${test_home}/.stale-in-lookalike")" \
            "$unclassified"
        # Removed by hand, as the report asks.
        while IFS= read -r name; do
            rm "$name"
        done <<< "$unclassified"
        assert_ls_lists "$test_home" "ls must list every link into the checkout and none into the look-alike ($variant)" \
            "$top" "$deep" "${nested}/physical-control" "${nested}/relative-control" "${nested}/relative-stale"
        output=$(legacy_envmaker "$test_home" --yes --dry-run del </dev/null)
        assert_contains "$output" "Would remove 5 managed link(s)" "the preview must count the same links ($variant)"
        assert_contains "$output" "$deep" "the preview must list the deep link ($variant)"
        for name in own ordinary-inside .ordinary-outside .stale-in-lookalike; do
            assert_not_contains "$output" "/${name}" "the preview must not list a link that names the look-alike ($variant, $name)"
        done
        [[ -L "$deep" && -L "${nested}/relative-control" ]] || fail "the preview must leave the links in place ($variant)"
        output=$(legacy_envmaker "$test_home" --yes del </dev/null)
        assert_contains "$output" "Removed 5 managed link(s)." "del must remove exactly the links into the checkout ($variant)"
        for name in "$top" "$deep" "${nested}/physical-control" "${nested}/relative-control" "${nested}/relative-stale"; do
            assert_absent "$name" "del must remove a link into the checkout ($variant)"
        done
        assert_file_content "${lookalike}/ordinary" ordinary "ordinary content stays ($variant)"
        assert_link_text "${lookalike}/own" ordinary "the look-alike's own relative link stays ($variant)"
        assert_link_text "${nested}/ordinary-inside" "${lookalike}/ordinary" "a link deep inside the look-alike to its own file stays ($variant)"
        assert_link_text "${test_home}/.ordinary-outside" "${lookalike}/ordinary" "a link from outside to the look-alike's file stays ($variant)"
        assert_link_text "${test_home}/.stale-in-lookalike" "${lookalike}/stale" "a stale link into the look-alike stays ($variant)"
        assert_file_content "${checkout}/common/app/share/app/data/deep/tracked" deep "source files stay ($variant)"
        assert_file_content "${checkout}/common/app/.top" top "source files stay ($variant)"
    done
}

# A link text is read as text. ".." is applied in one case only: the leading
# ".." components of a relative text step up from the directory that holds the
# link (the form Stow writes). After a named component, ".." means the parent
# of wherever that component leads, and ls and del never resolve it. In an
# absolute text they apply no ".." at all, also not one right after "/", which
# the kernel reads as "/". Every such link stops ls, the del preview and del
# with status 5 before anything is listed or unlinked, whatever its text
# resembles and wherever the kernel takes it, and stays for removal by hand.
# Nothing is inspected for that decision, so an unreadable directory on the
# path changes nothing. Rows: link path below HOME, link text, and what the
# kernel reaches through it (proof: a file in the checkout, root: the
# checkout, other: a file in another directory of HOME, elsewhere: a file
# outside HOME, none: not checked). HOME is also reached through a symlink once.
test_legacy_links_dotdot_in_link_text_is_not_resolved() {
    local tmpdir test_home real_home variant checkout other outside row name text reaches output status
    local classified unclassified overshoot
    local -a rows owned
    for variant in plain home-link; do
        tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
        real_home="${tmpdir}/home"
        test_home=$real_home
        outside="${tmpdir}/outside"
        mkdir -p "${real_home}/physical/branch" "${real_home}/physical/share" "${real_home}/deep/a/b" \
            "${tmpdir}/elsewhere/a" "${tmpdir}/elsewhere/locked/inner" "$outside"
        if [[ "$variant" == home-link ]]; then
            ln -s home "${tmpdir}/home-link"
            test_home="${tmpdir}/home-link"
        fi
        ln -s physical/branch "${test_home}/redirect"
        checkout="${test_home}/share"
        other="${test_home}/physical/share"
        legacy_one_root_checkout "$checkout" used
        mkdir -p "${checkout}/common/locked/inner"
        printf 'ordinary\n' > "${other}/ordinary"
        printf 'elsewhere\n' > "${tmpdir}/elsewhere/file"
        # Symlinks that lead out of the checkout and into it: from inside it,
        # straight to one of its directories, and to one of its ancestors.
        ln -s ../../physical "${checkout}/common/out"
        ln -s "${checkout}/common" "${outside}/hop"
        ln -s "$test_home" "${outside}/ancestor"
        write_dotfiles_config "$test_home" "$checkout"

        # Texts without "..", and relative texts whose ".." components all
        # lead, are classified as text (also when they step up past "/").
        owned=("${test_home}/.owned" "${test_home}/.owned-dot" "${test_home}/.through-source-link"
            "${test_home}/deep/a/b/owned-overshoot" "${test_home}/deep/a/b/owned-relative"
            "${test_home}/deep/a/b/stale-relative")
        ln -s "${checkout}/common/app/.proof" "${test_home}/.owned"
        ln -s ./share/common/app/.proof "${test_home}/.owned-dot"
        overshoot=$(printf "../%.0s" 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30)
        ln -s "${overshoot}${checkout#/}/common/app/.proof" "${test_home}/deep/a/b/owned-overshoot"
        ln -s "${checkout}/common/out/share/ordinary" "${test_home}/.through-source-link"
        ln -s ../../../share/./common/app/.proof "${test_home}/deep/a/b/owned-relative"
        ln -s ../../../share/gone/missing "${test_home}/deep/a/b/stale-relative"
        # Shown to lie outside the root without resolving anything.
        ln -s "${other}/ordinary" "${test_home}/.outside"
        ln -s ../../../physical/share/ordinary "${test_home}/deep/a/b/outside-relative"
        ln -s ../../../../elsewhere/file "${test_home}/deep/a/b/above-home"
        ln -s ../.. "${test_home}/deep/a/b/up-only"
        [[ "${test_home}/deep/a/b/owned-overshoot" -ef "${checkout}/common/app/.proof" &&
            "${test_home}/deep/a/b/owned-relative" -ef "${checkout}/common/app/.proof" &&
            "${test_home}/deep/a/b/outside-relative" -ef "${other}/ordinary" &&
            "${test_home}/deep/a/b/above-home" -ef "${tmpdir}/elsewhere/file" ]] ||
            fail "the classified fixture links must lead where they say ($variant)"
        classified=$(printf '%s\n' "${owned[@]}" "${test_home}/.outside" "${test_home}/deep/a/b/outside-relative" \
            "${test_home}/deep/a/b/above-home" "${test_home}/deep/a/b/up-only")
        assert_ls_lists "$test_home" "ls must classify texts without .. and relative texts with leading .. ($variant)" "${owned[@]}"

        rows=(
            # Under the root as text and to the kernel, live and stale.
            ".dd-under|${checkout}/common/../common/app/.proof|proof"
            "deep/a/b/dd-under-relative|../../../share/common/../common/app/.proof|proof"
            ".dd-under-from-root|/..${checkout}/common/../common/app/.proof|proof"
            ".dd-dot|${checkout}/common/./../common/app/.proof|proof"
            ".dd-trailing|${checkout}/common/..|root"
            ".dd-stale|${checkout}/gone/../missing|none"
            # Under the root as text, in another directory to the kernel.
            ".dd-resembles|${test_home}/redirect/../share/ordinary|other"
            "deep/a/b/dd-resembles-relative|../../../redirect/../share/ordinary|other"
            ".dd-leaves-through-link|${checkout}/common/out/../physical/share/ordinary|other"
            # Outside the root as text, under it to the kernel: out of a symlink
            # to a checkout directory, and of a real directory behind a
            # symlinked ancestor (absolute and relative).
            ".dd-hop|${outside}/hop/../common/app/.proof|proof"
            ".dd-ancestor|${outside}/ancestor/share/../share/common/app/.proof|proof"
            ".dd-ancestor-relative|../outside/ancestor/share/../share/common/app/.proof|proof"
            # Outside the root in both readings: that cannot be shown without
            # resolving the text either.
            ".dd-leaves-as-text|${checkout}/common/../../physical/share/ordinary|other"
            ".dd-unrelated|${tmpdir}/elsewhere/a/../file|elsewhere"
            # Absolute texts whose ".." comes right after "/": under the root
            # (live, stale, at the top of HOME and deep below it) and outside it.
            ".dd-absolute-leading|/..${checkout}/common/app/.proof|proof"
            ".dd-absolute-leading-twice|/../..${checkout}/common/app/.proof|proof"
            ".dd-absolute-leading-slashes|//..//.${checkout}/common/app/.proof|proof"
            "deep/a/b/dd-absolute-leading-deep|/..${checkout}/common/app/.proof|proof"
            ".dd-absolute-leading-root|/..${checkout}|root"
            ".dd-absolute-leading-stale|/..${checkout}/gone/missing|none"
            ".dd-absolute-leading-other|/..${other}/ordinary|other"
            ".dd-absolute-leading-elsewhere|/..${tmpdir}/elsewhere/file|elsewhere"
            ".dd-absolute-only|/..|none"
            # An unreadable directory on the path, before and after a prefix
            # that already leads into the checkout.
            ".dd-locked-in-root|${checkout}/common/locked/inner/../file|none"
            ".dd-locked-elsewhere|${tmpdir}/elsewhere/locked/inner/../file|none"
            ".dd-locked-after-hop|${outside}/hop/../common/locked/inner/../item|none"
        )
        # Root can read a mode-000 directory; the refusals are still checked then.
        [[ $EUID -eq 0 ]] || chmod 000 "${checkout}/common/locked" "${tmpdir}/elsewhere/locked"
        status=0
        (
            unclassified=""
            for row in "${rows[@]}"; do
                IFS='|' read -r name text reaches <<< "$row"
                ln -s "$text" "${test_home}/${name}"
                case "$reaches" in
                    proof) [[ "${test_home}/${name}" -ef "${checkout}/common/app/.proof" ]] ;;
                    root) [[ "${test_home}/${name}" -ef "$checkout" ]] ;;
                    other) [[ "${test_home}/${name}" -ef "${other}/ordinary" ]] ;;
                    elsewhere) [[ "${test_home}/${name}" -ef "${tmpdir}/elsewhere/file" ]] ;;
                    none) : ;;
                esac || fail "the fixture link ${name} must lead to ${reaches} ($variant)"
                # Alone: one such link is enough to stop every command.
                assert_unclassified_refused "$test_home" "${variant}, ${name}" "$classified" "${test_home}/${name}"
                rm "${test_home}/${name}"
                unclassified+="${test_home}/${name}"$'\n'
            done
            # All together: every one of them is named.
            for row in "${rows[@]}"; do
                IFS='|' read -r name text reaches <<< "$row"
                ln -s "$text" "${test_home}/${name}"
            done
            assert_unclassified_refused "$test_home" "${variant}, all" "$classified" "$unclassified"
            # The scan itself releases no record, complete or partial.
            status=0
            output=$(XDG_STATE_HOME="${test_home}/.local/state" perl "${REPO_ROOT}/bin/legacy_links.pl" scan \
                "$test_home" "$checkout" "${real_home}/share" 2>/dev/null | tr '\0' '\n') || status=$?
            [[ $status -eq 5 && -z "$output" ]] || fail "the scan must exit 5 without records ($variant, got ${status}): ${output}"
            # With a directory the walk cannot enter as well, the scan is
            # incomplete (status 2) and still names the unclassified links.
            if [[ $EUID -ne 0 ]]; then
                mkdir -m 000 "${real_home}/unreadable"
                for name in ls "--yes --dry-run del" "--yes del"; do
                    status=0
                    # shellcheck disable=SC2086 # The command is a fixed word list.
                    output=$(legacy_envmaker "$test_home" $name </dev/null 2>&1) || status=$?
                    [[ $status -eq 2 ]] || fail "${name} must report an incomplete scan first ($variant, got ${status}): ${output}"
                    assert_contains "$output" "incomplete scan of ${test_home}" "${name} must report the incomplete scan ($variant)"
                    assert_contains "$output" "${#rows[@]} link(s) below ${test_home} could not be classified" \
                        "${name} must still name the unclassified links ($variant)"
                    for text in "Symlinks to dotfiles" "Links to remove" "Would remove" "Removed" "Unlinked"; do
                        assert_not_contains "$output" "$text" "${name} must not report a scan result ($variant)"
                    done
                done
                rmdir "${real_home}/unreadable"
                for name in "${owned[@]}"; do
                    [[ -L "$name" ]] || fail "an incomplete scan must not unlink ${name} ($variant)"
                done
            fi
            # Removed by hand, as the report asks.
            for row in "${rows[@]}"; do
                IFS='|' read -r name text reaches <<< "$row"
                rm "${test_home}/${name}"
            done
        ) || status=$?
        [[ $EUID -eq 0 ]] || chmod 755 "${checkout}/common/locked" "${tmpdir}/elsewhere/locked"
        [[ $status -eq 0 ]] || exit "$status"

        assert_ls_lists "$test_home" "ls must work again once the unclassified links are gone ($variant)" "${owned[@]}"
        output=$(legacy_envmaker "$test_home" --yes --dry-run del </dev/null)
        assert_contains "$output" "Would remove ${#owned[@]} managed link(s)" "the preview must count the same links ($variant)"
        assert_not_contains "$output" "outside" "the preview must not list a link that lies outside the root ($variant)"
        output=$(legacy_envmaker "$test_home" --yes del </dev/null)
        assert_contains "$output" "Removed ${#owned[@]} managed link(s)." "del must remove exactly the links under the root ($variant)"
        for name in "${owned[@]}"; do
            assert_absent "$name" "del must remove ${name} ($variant)"
        done
        assert_link_text "${test_home}/.outside" "${other}/ordinary" "an absolute link to another directory stays ($variant)"
        assert_link_text "${test_home}/deep/a/b/outside-relative" ../../../physical/share/ordinary \
            "a relative link to another directory stays ($variant)"
        assert_link_text "${test_home}/deep/a/b/above-home" ../../../../elsewhere/file "a relative link that leaves HOME stays ($variant)"
        assert_link_text "${test_home}/deep/a/b/up-only" ../.. "a link to a parent directory stays ($variant)"
        assert_file_content "${other}/ordinary" ordinary "the other directory's file stays ($variant)"
        assert_file_content "${checkout}/common/app/.proof" used "source files stay ($variant)"
        assert_link_text "${checkout}/common/out" ../../physical "the symlink inside the checkout stays ($variant)"
        assert_link_text "${checkout}/notes/a/b/c/d/current" document "a link inside the checkout stays ($variant)"
    done
}

# A root whose name ends in a newline, next to a different root without it.
# Every command must use the named root: through an alias, directly, with a
# home prefix and as a relative path. Shell captures must not drop the byte.
test_legacy_links_root_name_ending_in_newline() {
    local tmpdir test_home roots actual decoy variant root output checkout suffix
    local newline=$'\n'
    suffix="parts/application/printf/completions/.shellinclude/completions_printf.sh"
    for variant in alias direct home-prefix relative; do
        tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
        test_home="${tmpdir}/home"
        roots="${test_home}/roots"
        actual="${roots}/line-ending${newline}"
        decoy="${roots}/line-ending"
        for checkout in "$actual" "$decoy"; do
            legacy_one_root_checkout "$checkout" "${checkout##*/}"
            mkdir -p "${checkout}/parts/application"
            printf 'function demo_function {\n    :\n}\n' > "${checkout}/notes/functions.sh"
            printf '%s\n' "alias demo='printf demo'" > "${checkout}/notes/aliases.zsh"
        done
        ln -s "${actual}/common/app/.owned" "${test_home}/.owned"
        ln -s "${decoy}/common/app/.unrelated" "${test_home}/.unrelated"
        printf '#compdef printf\n' > "${tmpdir}/input"
        # shellcheck disable=SC2088 # envmaker expands the home prefix itself.
        case "$variant" in
            alias)
                # Only here: elsewhere a link to the root itself would count.
                ln -s "roots/line-ending${newline}" "${test_home}/configured-root"
                root="${test_home}/configured-root"
                ;;
            direct) root=$actual ;;
            home-prefix) root="~/roots/line-ending${newline}" ;;
            relative) root="line-ending${newline}" ;;
        esac

        output=$(legacy_run_from "$roots" "$test_home" bash "$ENVMAKER_SH" --dotfiles-dir "$root" listdirs </dev/null)
        assert_contains "$output" "${actual}/common" "listdirs must use the root that ends in a newline ($variant)"
        assert_not_contains "$output" "${decoy}/common" "listdirs must not use the neighbour ($variant)"
        legacy_run_from "$roots" "$test_home" bash "$ENVMAKER_SH" --dotfiles-dir "$root" --yes execstow stow >/dev/null </dev/null
        [[ -L "${test_home}/.proof" && "${test_home}/.proof" -ef "${actual}/common/app/.proof" ]] ||
            fail "execstow must link from the root that ends in a newline ($variant)"

        output=$(legacy_run_from "$roots" "$test_home" bash "$ENVMAKER_SH" --dotfiles-dir "$root" ls </dev/null)
        [[ "$output" == "$(printf 'Symlinks to dotfiles:\n\n%s\n%s\n' "${test_home}/.owned" "${test_home}/.proof")" ]] ||
            fail "ls must list exactly the links into the named root ($variant): $output"
        output=$(legacy_run_from "$roots" "$test_home" bash "$ENVMAKER_SH" --dotfiles-dir "$root" --yes --dry-run del </dev/null)
        assert_contains "$output" "Would remove 2 managed link(s)" "the preview must count the links into the named root ($variant)"
        assert_contains "$output" "${test_home}/.owned" "the preview must list the link into the named root ($variant)"
        assert_not_contains "$output" "${test_home}/.unrelated" "the preview must not list a link into the neighbour ($variant)"

        output=$(legacy_run_from "$roots" "$test_home" bash "$ADD_COMPLETION_SH" --dry-run --dotfiles-dir "$root" printf \
            < "${tmpdir}/input" 2>&1) || fail "the completion preview must succeed ($variant): $output"
        assert_contains "$output" "Would save Zsh completion: ${actual}/${suffix}" \
            "the completion preview must name the root that ends in a newline ($variant)"
        assert_not_contains "$output" "${decoy}/${suffix}" "the completion preview must not name the neighbour ($variant)"
        # The rewrite utilities walk and print the root as spelled, and do not
        # descend through a symlinked root, so they have no alias case.
        if [[ "$variant" != alias ]]; then
            output=$(legacy_run_from "$roots" "$test_home" bash "${REPO_ROOT}/util/remove_function_keyword.sh" --dry-run \
                --dotfiles-dir "$root" 2>&1) || fail "the function rewrite preview must succeed ($variant): $output"
            assert_contains "$output" "line-ending${newline}/notes/functions.sh" \
                "the function rewrite preview must use the root that ends in a newline ($variant)"
            assert_not_contains "$output" "line-ending/notes" "the function rewrite preview must not use the neighbour ($variant)"
            output=$(legacy_run_from "$roots" "$test_home" bash "${REPO_ROOT}/util/convert_aliases_to_functions.sh" --dry-run \
                --dotfiles-dir "$root" 2>&1) || fail "the alias rewrite preview must succeed ($variant): $output"
            assert_contains "$output" "line-ending${newline}/notes/aliases.zsh" \
                "the alias rewrite preview must use the root that ends in a newline ($variant)"
            assert_not_contains "$output" "line-ending/notes" "the alias rewrite preview must not use the neighbour ($variant)"
        fi

        output=$(legacy_run_from "$roots" "$test_home" bash "$ENVMAKER_SH" --dotfiles-dir "$root" --yes del </dev/null)
        assert_contains "$output" "Removed 2 managed link(s)." "del must remove the links into the named root ($variant)"
        assert_absent "${test_home}/.owned" "del must remove the link into the named root ($variant)"
        assert_link_text "${test_home}/.unrelated" "${decoy}/common/app/.unrelated" "a link into the neighbour stays ($variant)"
        [[ "$variant" != alias || ( -L "${test_home}/configured-root" && "${test_home}/configured-root" -ef "$actual" ) ]] ||
            fail "the configured alias must stay and name the root that ends in a newline ($variant)"
        assert_absent "${decoy}/${suffix}" "the previews must not write into the neighbour ($variant)"
        assert_absent "${actual}/${suffix}" "the previews must not write into the root ($variant)"
    done
}

# The completion importer resolves the root with the same shared function, so
# the file it saves, the directory Stow runs in and the ls/del scan agree.
test_legacy_links_completion_import_uses_the_same_root() {
    local tmpdir test_home run_dir variant used decoy output saved link
    local -a root_option
    for variant in dotdot relative; do
        tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
        test_home="${tmpdir}/home"
        run_dir="${tmpdir}/invocation"
        mkdir -p "${test_home}/search" "$run_dir"
        if [[ "$variant" == dotdot ]]; then
            used="${test_home}/physical/dotfiles"
            decoy="${test_home}/dotfiles"
            mkdir -p "${test_home}/physical/branch"
            ln -s physical/branch "${test_home}/redirect"
            root_option=(--dotfiles-dir "${test_home}/redirect/../dotfiles")
        else
            used="${run_dir}/dotfiles"
            decoy="${test_home}/search/dotfiles"
            root_option=(--dotfiles-dir dotfiles)
        fi
        legacy_one_root_checkout "$used" used
        legacy_one_root_checkout "$decoy" decoy
        mkdir -p "${used}/parts/application" "${decoy}/parts/application/printf/completions/.shellinclude"
        printf 'decoy\n' > "${decoy}/parts/application/printf/completions/.shellinclude/decoy.sh"
        printf '#compdef printf\n' > "${tmpdir}/input"

        output=$(legacy_run_from "$run_dir" "$test_home" bash "$ADD_COMPLETION_SH" "${root_option[@]}" printf \
            < "${tmpdir}/input" 2>&1) || fail "the completion import must succeed ($variant): $output"
        saved="${used}/parts/application/printf/completions/.shellinclude/completions_printf.sh"
        link="${test_home}/.shellinclude/completions_printf.sh"
        assert_file_content "$saved" '#compdef printf' "the import must save into the kernel's reading of the root ($variant)"
        assert_absent "${decoy}/parts/application/printf/completions/.shellinclude/completions_printf.sh" \
            "the import must not save into the decoy ($variant)"
        [[ -L "$link" && "$link" -ef "$saved" ]] || fail "Stow must link the saved completion ($variant): $output"
        assert_absent "${test_home}/.shellinclude/decoy.sh" "Stow must not run in the decoy ($variant)"

        if [[ "$variant" == dotdot ]]; then
            # ls and del refuse the ".." spelling and take the plain path of the same root.
            assert_dot_root_refused "$run_dir" "$test_home" "$variant" "$link" "${root_option[@]}"
            root_option=(--dotfiles-dir "$used")
        fi
        output=$(legacy_envmaker_from "$run_dir" "$test_home" "${root_option[@]}" ls </dev/null)
        [[ "$output" == "$(printf 'Symlinks to dotfiles:\n\n%s\n' "$link")" ]] ||
            fail "ls must list exactly the link the import created ($variant): $output"
        output=$(legacy_envmaker_from "$run_dir" "$test_home" "${root_option[@]}" --yes del </dev/null)
        assert_contains "$output" "Removed 1 managed link(s)." "del must remove the link the import created ($variant)"
        assert_absent "$link" "del must remove the link the import created ($variant)"
        assert_file_content "$saved" '#compdef printf' "the saved completion stays ($variant)"
        assert_link_text "${decoy}/notes/a/b/c/d/current" document "a link inside the decoy stays ($variant)"
    done
}

# A root that cannot be entered is never replaced by the current directory:
# discovery and Stow refuse, while ls and del still match stale links.
test_legacy_links_unentered_root_is_not_the_current_directory() {
    local tmpdir test_home run_dir variant configured output status command
    for variant in missing-parent locked; do
        if [[ "$variant" == locked && $(id -u) -eq 0 ]]; then
            skip_test "running as root: a mode-000 directory can still be entered (the missing-parent part ran)"
            continue
        fi
        tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
        test_home="${tmpdir}/home"
        mkdir -p "$test_home"
        # The current directory offers a checkout under the names a fallback would use.
        legacy_one_root_checkout "${tmpdir}/invocation/dotfiles" decoy
        if [[ "$variant" == missing-parent ]]; then
            configured="${tmpdir}/gone/parent/dotfiles"
            run_dir="${tmpdir}/invocation"
        else
            configured="${tmpdir}/locked-dotfiles"
            run_dir="${tmpdir}/invocation/dotfiles"
            mkdir -p "${configured}/common" "${configured}/parts"
            chmod 000 "$configured"
        fi
        ln -s "${configured}/common/app/.stale" "${test_home}/.stale"

        for command in listdirs "--yes execstow stow"; do
            status=0
            # shellcheck disable=SC2086 # The command is a fixed word list.
            output=$(legacy_envmaker_from "$run_dir" "$test_home" --dotfiles-dir "$configured" $command </dev/null 2>&1) || status=$?
            if [[ $status -eq 0 || "$output" != *"Dotfiles directory not found or not accessible: ${configured}"* ]]; then
                [[ "$variant" != locked ]] || chmod 755 "$configured"
                fail "${command} must refuse a root it cannot enter ($variant, status $status): $output"
            fi
        done
        status=0
        output=$(legacy_envmaker_from "$run_dir" "$test_home" --dotfiles-dir "$configured" ls </dev/null 2>&1) || status=$?
        [[ "$variant" != locked ]] || chmod 755 "$configured"
        assert_absent "${test_home}/.proof" "Stow must not run from the current directory ($variant)"
        [[ $status -eq 0 && "$output" == "$(printf 'Symlinks to dotfiles:\n\n%s\n' "${test_home}/.stale")" ]] ||
            fail "ls must still list stale links into the configured root ($variant, status $status): $output"
        output=$(legacy_envmaker_from "$run_dir" "$test_home" --dotfiles-dir "$configured" --yes del </dev/null)
        assert_contains "$output" "Removed 1 managed link(s)." "del must remove the stale link ($variant)"
        assert_absent "${test_home}/.stale" "del must remove the stale link ($variant)"
        assert_link_text "${tmpdir}/invocation/dotfiles/notes/a/b/c/d/current" document \
            "links in the current directory's checkout stay ($variant)"
    done
}

# The scan helper takes the resolved root explicitly and stops, before any
# record, unless it and the configured path are the same directory or are both
# missing. It also stops when either path has a "." or ".." component. Rows:
# configured path, resolved root, expected exit status, and the one link an
# agreed root must report.
test_legacy_links_scan_refuses_another_resolved_root() {
    local tmpdir test_home checkout other row configured resolved expected link output status
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    checkout="${tmpdir}/dotfiles"
    other="${tmpdir}/other"
    mkdir -p "$test_home" "${checkout}/common" "${other}/common"
    ln -s "$checkout" "${tmpdir}/alias"
    ln -s "${checkout}/common/a" "${test_home}/.a"
    ln -s "${other}/common/b" "${test_home}/.b"
    ln -s "${tmpdir}/gone/common/c" "${test_home}/.c"
    # Names that only start with dots are ordinary components.
    mkdir -p "${tmpdir}/.dot..files/...d/common"
    ln -s "${tmpdir}/.dot..files/...d/common/h" "${test_home}/.h"
    for row in \
        "${tmpdir}/.dot..files/...d|${tmpdir}/.dot..files/...d|0|.h" \
        "${checkout}|${checkout}|0|.a" "${tmpdir}/alias|${checkout}|0|.a" "${tmpdir}/gone|${tmpdir}/gone|0|.c" \
        "${checkout}|${other}|3|" "${tmpdir}/alias|${other}|3|" "${checkout}|${tmpdir}/gone|3|" \
        "${tmpdir}/gone|${checkout}|3|" "${checkout}|dotfiles|3|" "${tmpdir}/gone|gone|3|" "${checkout}||3|" \
        "dotfiles|${checkout}|0|.a" "${tmpdir}/other/../dotfiles|${checkout}|3|" "${checkout}/.|${checkout}|3|" \
        "./dotfiles|${checkout}|3|" ".|${checkout}|3|" "..|${checkout}|3|" "${tmpdir}/gone/../missing|${tmpdir}/missing|3|" \
        "${checkout}|${tmpdir}/other/../dotfiles|3|" "${checkout}|${checkout}/.|3|"; do
        IFS='|' read -r configured resolved expected link <<< "$row"
        status=0
        output=$(cd "$tmpdir" && XDG_STATE_HOME="${test_home}/.local/state" perl "${REPO_ROOT}/bin/legacy_links.pl" scan \
            "$test_home" "$configured" "$resolved" 2>/dev/null | tr '\0' '\n') || status=$?
        [[ $status -eq $expected ]] || fail "scan ${configured} with resolved root '${resolved}' must exit ${expected} (got $status)"
        if [[ $expected -eq 0 ]]; then
            assert_contains "$output" "${test_home}/${link}" "an agreed root must report its link (${configured})"
            assert_not_contains "$output" "${test_home}/.b" "a link into another directory is never a record (${configured})"
        else
            [[ -z "$output" ]] || fail "a refused root must not produce records (${configured}, '${resolved}'): $output"
        fi
    done
    status=0
    output=$(XDG_STATE_HOME="${test_home}/.local/state" perl "${REPO_ROOT}/bin/legacy_links.pl" scan "$test_home" "$checkout" 2>&1) ||
        status=$?
    [[ $status -eq 1 ]] || fail "scan without a resolved root must be a usage error (got $status)"
    assert_contains "$output" "Usage: legacy_links.pl scan HOME ROOT RESOLVED" "the usage must name the resolved root"
    output=$(XDG_STATE_HOME="${test_home}/.local/state" perl "${REPO_ROOT}/bin/legacy_links.pl" scan "$test_home" "$checkout" \
        "$other" 2>&1) && fail "a disagreeing root must fail"
    assert_contains "$output" "does not name the directory that envmaker resolved" "the refusal must name the disagreement"
    output=$(XDG_STATE_HOME="${test_home}/.local/state" perl "${REPO_ROOT}/bin/legacy_links.pl" scan "$test_home" \
        "${tmpdir}/other/../dotfiles" "$checkout" 2>&1) && fail "a root with a .. component must fail"
    assert_contains "$output" "Refusing the dotfiles root ${tmpdir}/other/../dotfiles" "the refusal must name the spelling"
    assert_contains "$output" "Configure the plain path of the dotfiles directory (${checkout})" \
        "the refusal must offer the resolved plain path"
    for link in .a .b .c; do
        [[ -L "${test_home}/${link}" ]] || fail "a refused scan must leave ${link} in place"
    done
}

# An entry on a configured path that cannot be inspected stops the scan.
test_legacy_links_trace_errors_fail_the_scan() {
    local tmpdir test_home dotfiles_dir output status
    if [[ $(id -u) -eq 0 ]]; then
        skip_test "running as root: a mode-000 directory cannot make inspection fail"
        return 0
    fi
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/common" "$test_home" "${tmpdir}/locked/state" "${tmpdir}/locked/dotfiles"
    write_dotfiles_config "$test_home" "$dotfiles_dir"
    ln -s "${dotfiles_dir}/common/.keeprc" "${test_home}/.keeprc"
    chmod 000 "${tmpdir}/locked"
    local ls_status=0 ls_output del_status=0 del_output helper_status=0 helper_output
    ls_output=$(legacy_envmaker_state "$test_home" "${tmpdir}/locked/state" ls </dev/null 2>&1) || ls_status=$?
    del_output=$(legacy_envmaker_state "$test_home" "${tmpdir}/locked/state" --yes del </dev/null 2>&1) || del_status=$?
    helper_output=$(XDG_STATE_HOME="${test_home}/.local/state" perl "${REPO_ROOT}/bin/legacy_links.pl" scan \
        "$test_home" "${tmpdir}/locked/dotfiles" "${tmpdir}/locked/dotfiles" 2>&1) || helper_status=$?
    chmod 755 "${tmpdir}/locked"
    [[ $ls_status -eq 2 ]] || fail "ls must stop when the state path cannot be inspected (got $ls_status): $ls_output"
    assert_contains "$ls_output" "cannot resolve envmaker's state path" "ls must name the state path"
    assert_contains "$ls_output" "Permission denied" "ls must name the inspection error"
    assert_not_contains "$ls_output" "Symlinks to dotfiles:" "ls must not print a partial list"
    [[ $del_status -eq 2 ]] || fail "del must stop when the state path cannot be inspected (got $del_status): $del_output"
    assert_contains "$del_output" "Permission denied" "del must name the inspection error"
    [[ $helper_status -eq 2 ]] || fail "the scan must stop when the root path cannot be inspected (got $helper_status)"
    assert_contains "$helper_output" "cannot resolve the configured dotfiles path" "the scan must name the root path"
    assert_link_text "${test_home}/.keeprc" "${dotfiles_dir}/common/.keeprc" "an inspection error must not unlink"
}

# A directory is swapped right after it was inspected and before it is opened.
test_legacy_links_directory_swapped_during_scan() {
    local tmpdir test_home dotfiles_dir output status replacement command
    # symlink: the directory becomes a symlink to a directory with an owned link.
    # directory: it becomes a different real directory.
    for replacement in symlink directory; do
        for command in ls del; do
            tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
            test_home="${tmpdir}/home"
            dotfiles_dir="${tmpdir}/dotfiles"
            mkdir -p "${dotfiles_dir}/common" "${test_home}/a-first" "${test_home}/victim" "${tmpdir}/outside"
            write_dotfiles_config "$test_home" "$dotfiles_dir"
            ln -s "${dotfiles_dir}/common/good" "${test_home}/a-first/.good"
            ln -s "${dotfiles_dir}/common/v" "${test_home}/victim/.v"
            ln -s "${dotfiles_dir}/common/o" "${tmpdir}/outside/.o"
            local fault="swap-dir:victim:"
            [[ "$replacement" == directory ]] || fault="swap-dir:victim:${tmpdir}/outside"
            status=0
            if [[ "$command" == ls ]]; then
                output=$(legacy_envmaker_fault "$fault" "$test_home" ls </dev/null 2>&1) || status=$?
            else
                output=$(legacy_envmaker_fault "$fault" "$test_home" --yes del </dev/null 2>&1) || status=$?
            fi
            [[ $status -ne 0 ]] || fail "$command must fail when a directory changes during the scan ($replacement): $output"
            assert_contains "$output" "cannot enter ${test_home}/victim: changed during the scan" \
                "$command must name the changed directory ($replacement)"
            assert_not_contains "$output" "Symlinks to dotfiles:" "$command must not print a partial list ($replacement)"
            assert_link_text "${test_home}/a-first/.good" "${dotfiles_dir}/common/good" "$command must not unlink ($replacement)"
            assert_link_text "${test_home}/victim.moved/.v" "${dotfiles_dir}/common/v" "the moved directory's link stays ($replacement)"
            assert_link_text "${tmpdir}/outside/.o" "${dotfiles_dir}/common/o" "links behind the replacement stay ($replacement)"
        done
    done
}

# I/O errors from tests/LegacyLinksFault.pm, after a valid candidate was seen.
test_legacy_links_io_errors_fail_the_scan() {
    local tmpdir test_home dotfiles_dir output status fault command
    for fault in readdir-eio:zz-dir lstat-eio:zz-bad; do
        for command in ls del; do
            tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
            test_home="${tmpdir}/home"
            dotfiles_dir="${tmpdir}/dotfiles"
            mkdir -p "${dotfiles_dir}/common" "${test_home}/a-first" "${test_home}/zz-dir"
            write_dotfiles_config "$test_home" "$dotfiles_dir"
            ln -s "${dotfiles_dir}/common/good" "${test_home}/a-first/.good"
            ln -s "${dotfiles_dir}/common/inner" "${test_home}/zz-dir/.inner"
            ln -s "${dotfiles_dir}/common/bad" "${test_home}/zz-bad"
            status=0
            if [[ "$command" == ls ]]; then
                output=$(legacy_envmaker_fault "$fault" "$test_home" ls </dev/null 2>&1) || status=$?
            else
                output=$(legacy_envmaker_fault "$fault" "$test_home" --yes del </dev/null 2>&1) || status=$?
            fi
            [[ $status -ne 0 ]] || fail "$command must fail on an I/O error ($fault): $output"
            assert_contains "$output" "incomplete scan" "$command must report an incomplete scan ($fault)"
            assert_contains "$output" "Input/output error" "$command must name the I/O error ($fault)"
            assert_not_contains "$output" "Symlinks to dotfiles:" "$command must not print a partial list ($fault)"
            assert_link_text "${test_home}/a-first/.good" "${dotfiles_dir}/common/good" "$command must keep the earlier candidate ($fault)"
            assert_link_text "${test_home}/zz-dir/.inner" "${dotfiles_dir}/common/inner" "$command must keep links in the failed directory ($fault)"
            assert_link_text "${test_home}/zz-bad" "${dotfiles_dir}/common/bad" "$command must keep the failed entry ($fault)"
        done
    done
}

test_legacy_links_preview_and_newline_name() {
    local tmpdir test_home dotfiles_dir newline_link output
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/common" "${test_home}/.config/deep/er/still"
    printf 'nl\n' > "${dotfiles_dir}/common/nl"
    write_dotfiles_config "$test_home" "$dotfiles_dir"
    newline_link="${test_home}/.config/deep/er/still/new"$'\n'"line"
    ln -s "${dotfiles_dir}/common/nl" "$newline_link"
    # Neighbours named like the halves of the newline name must survive.
    ln -s "${tmpdir}/elsewhere" "${test_home}/.config/deep/er/still/new"
    printf 'line\n' > "${test_home}/.config/deep/er/still/line"
    ln -s "${dotfiles_dir}/common/top" "${test_home}/.top"

    assert_ls_lists "$test_home" "ls must list the newline name as one path" "$newline_link" "${test_home}/.top"
    output=$(legacy_envmaker "$test_home" --yes --dry-run del </dev/null)
    assert_contains "$output" "Would remove 2 managed link(s); no links were changed." "preview must count both links"
    assert_link_text "$newline_link" "${dotfiles_dir}/common/nl" "preview must leave the newline link"
    assert_link_text "${test_home}/.top" "${dotfiles_dir}/common/top" "preview must leave links"
    output=$(legacy_envmaker "$test_home" --yes del </dev/null)
    assert_contains "$output" "Removed 2 managed link(s)." "del must remove both links"
    assert_absent "$newline_link" "del must remove the link with a newline in its name"
    assert_absent "${test_home}/.top" "del must remove the top-level link"
    assert_link_text "${test_home}/.config/deep/er/still/new" "${tmpdir}/elsewhere" "a neighbour named like a name fragment stays"
    assert_file_content "${test_home}/.config/deep/er/still/line" line "a file named like a name fragment stays"
    assert_file_content "${dotfiles_dir}/common/nl" nl "the source stays"
}

test_legacy_links_scan_failure_and_ambiguous_root() {
    local tmpdir test_home dotfiles_dir output status
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/common" "${test_home}/.private"
    write_dotfiles_config "$test_home" "$dotfiles_dir"
    ln -s "${dotfiles_dir}/common/.keeprc" "${test_home}/.keeprc"
    ln -s "${test_home}/.private" "${test_home}/.home-link"

    if [[ $(id -u) -ne 0 ]]; then
        chmod 000 "${test_home}/.private"
        status=0
        output=$(legacy_envmaker "$test_home" ls </dev/null 2>&1) || status=$?
        local del_status=0 del_output
        del_output=$(legacy_envmaker "$test_home" --yes del </dev/null 2>&1) || del_status=$?
        chmod 755 "${test_home}/.private"
        [[ $status -ne 0 ]] || fail "ls must fail on an incomplete scan"
        assert_contains "$output" "incomplete scan" "ls must name the incomplete scan"
        assert_not_contains "$output" "Symlinks to dotfiles:" "ls must not print a partial list"
        [[ $del_status -ne 0 ]] || fail "del must fail on an incomplete scan"
        assert_contains "$del_output" "cannot enter ${test_home}/.private" "del must name the unreadable directory"
        assert_link_text "${test_home}/.keeprc" "${dotfiles_dir}/common/.keeprc" "an incomplete scan must not unlink"
    else
        skip_test "running as root: the unreadable-directory part cannot run (the ambiguous-root part still runs)"
    fi

    # HOME itself, or an ancestor of it, as the root would claim every home link.
    for root in "$test_home" "$tmpdir" /; do
        status=0
        output=$(legacy_envmaker "$test_home" --yes --dotfiles-dir "$root" del </dev/null 2>&1) || status=$?
        [[ $status -ne 0 ]] || fail "del must refuse the ambiguous root $root"
        assert_contains "$output" "Ambiguous dotfiles root" "del must name the ambiguous root"
        status=0
        output=$(legacy_envmaker "$test_home" --dotfiles-dir "$root" ls </dev/null 2>&1) || status=$?
        [[ $status -ne 0 ]] || fail "ls must refuse the ambiguous root $root"
    done
    assert_link_text "${test_home}/.home-link" "${test_home}/.private" "an ambiguous root must not unlink"
    assert_link_text "${test_home}/.keeprc" "${dotfiles_dir}/common/.keeprc" "an ambiguous root must not unlink"
}

test_legacy_links_empty_scan_succeeds() {
    local tmpdir test_home dotfiles_dir output
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/common" "${test_home}/.config"
    write_dotfiles_config "$test_home" "$dotfiles_dir"
    ln -s "${tmpdir}/elsewhere" "${test_home}/.unrelated"

    assert_ls_lists "$test_home" "ls must report zero links" "No links managed by ${dotfiles_dir} were found."
    # No confirmation is needed when there is nothing to remove.
    output=$(legacy_envmaker "$test_home" del </dev/null) || fail "del of an empty scan must succeed"
    assert_contains "$output" "No links managed by ${dotfiles_dir} were found." "del must report zero links"
    assert_link_text "${test_home}/.unrelated" "${tmpdir}/elsewhere" "unrelated links stay"
}

# Drives the real interactive confirmation; HOOK changes HOME after the scan
# and confirmation prompt, before the first unlink.
legacy_del_with_hook() {
    local test_home="$1" hook="$2"
    HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config" XDG_STATE_HOME="$test_home/.local/state" \
        XDG_DATA_HOME="$test_home/.local/share" XDG_CACHE_HOME="$test_home/.cache" TERM=dumb \
        python3 -I "${REPO_ROOT}/tests/pty_confirm.py" "Do you wish to continue?" "$hook" y -- \
        bash "$ENVMAKER_SH" del
}

test_legacy_links_replaced_link_after_confirmation_stops() {
    local tmpdir test_home dotfiles_dir hook output status variant
    for variant in recreated unrelated file; do
        tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
        test_home="${tmpdir}/home"
        dotfiles_dir="${tmpdir}/dotfiles"
        mkdir -p "${dotfiles_dir}/common" "$test_home"
        write_dotfiles_config "$test_home" "$dotfiles_dir"
        ln -s "${dotfiles_dir}/common/a" "${test_home}/.a"
        ln -s "${dotfiles_dir}/common/b" "${test_home}/.b"
        ln -s "${dotfiles_dir}/common/c" "${test_home}/.c"
        hook="${tmpdir}/replace_link.sh"
        case "$variant" in
            # Same text, new link; the file system may reuse the inode number,
            # so the sleep makes the ctime differ even at 1 s resolution.
            recreated) printf '#!/usr/bin/env bash\nsleep 1.1\nmv %q %q && ln -s %q %q\n' "${test_home}/.b" "${tmpdir}/old-b" \
                "${dotfiles_dir}/common/b" "${test_home}/.b" > "$hook" ;;
            unrelated) printf '#!/usr/bin/env bash\nmv %q %q && ln -s %q %q\n' "${test_home}/.b" "${tmpdir}/old-b" \
                "${tmpdir}/elsewhere" "${test_home}/.b" > "$hook" ;;
            file) printf '#!/usr/bin/env bash\nmv %q %q && printf user > %q\n' "${test_home}/.b" "${tmpdir}/old-b" \
                "${test_home}/.b" > "$hook" ;;
        esac
        chmod +x "$hook"

        status=0
        output=$(legacy_del_with_hook "$test_home" "$hook") || status=$?
        [[ $status -ne 0 ]] || fail "del must stop nonzero when a link was replaced after confirmation ($variant)"
        assert_contains "$output" "del stopped at ${test_home}/.b:" "del must name the replaced link ($variant)"
        assert_contains "$output" "removed 1 of 3 link(s) before stopping" "del must account for removed links ($variant)"
        assert_absent "${test_home}/.a" "the link before the change is removed ($variant)"
        assert_link_text "${test_home}/.c" "${dotfiles_dir}/common/c" "links after the change stay ($variant)"
        case "$variant" in
            recreated) assert_link_text "${test_home}/.b" "${dotfiles_dir}/common/b" "the recreated link stays" ;;
            unrelated) assert_link_text "${test_home}/.b" "${tmpdir}/elsewhere" "the unrelated replacement stays" ;;
            file) assert_file_content "${test_home}/.b" user "the replacing file stays" ;;
        esac
    done
}

test_legacy_links_replaced_parent_after_confirmation_stops() {
    local tmpdir test_home dotfiles_dir hook output status=0 variant
    # moved: the same link stays reachable through a symlinked parent, so only
    # the parent path recheck can refuse it.
    for variant in symlink directory moved; do
        tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
        test_home="${tmpdir}/home"
        dotfiles_dir="${tmpdir}/dotfiles"
        mkdir -p "${dotfiles_dir}/common" "${test_home}/sub" "${tmpdir}/outside"
        write_dotfiles_config "$test_home" "$dotfiles_dir"
        ln -s "${dotfiles_dir}/common/a" "${test_home}/.a"
        ln -s "${dotfiles_dir}/common/b" "${test_home}/sub/.b"
        ln -s "${dotfiles_dir}/common/z" "${test_home}/zz"
        ln -s "${dotfiles_dir}/common/b" "${tmpdir}/outside/.b"
        hook="${tmpdir}/replace_parent.sh"
        case "$variant" in
            symlink) printf '#!/usr/bin/env bash\nmv %q %q && ln -s %q %q\n' "${test_home}/sub" "${test_home}/sub.moved" \
                "${tmpdir}/outside" "${test_home}/sub" > "$hook" ;;
            directory) printf '#!/usr/bin/env bash\nmv %q %q && mkdir %q && ln -s %q %q\n' "${test_home}/sub" "${test_home}/sub.moved" \
                "${test_home}/sub" "${dotfiles_dir}/common/b" "${test_home}/sub/.b" > "$hook" ;;
            moved) printf '#!/usr/bin/env bash\nmv %q %q && ln -s sub.moved %q\n' "${test_home}/sub" "${test_home}/sub.moved" \
                "${test_home}/sub" > "$hook" ;;
        esac
        chmod +x "$hook"

        status=0
        output=$(legacy_del_with_hook "$test_home" "$hook") || status=$?
        [[ $status -ne 0 ]] || fail "del must stop nonzero when a parent was replaced ($variant)"
        assert_contains "$output" "del stopped at ${test_home}/sub/.b" "del must name the link under the replaced parent ($variant)"
        assert_contains "$output" "removed 1 of 3 link(s) before stopping" "del must account for removed links ($variant)"
        assert_absent "${test_home}/.a" "the link before the change is removed ($variant)"
        assert_link_text "${test_home}/sub.moved/.b" "${dotfiles_dir}/common/b" "the moved link stays ($variant)"
        [[ "$variant" != moved ]] ||
            assert_link_text "${test_home}/sub" sub.moved "the symlinked parent stays"
        assert_link_text "${test_home}/sub/.b" "${dotfiles_dir}/common/b" "the link under the new parent stays ($variant)"
        assert_link_text "${tmpdir}/outside/.b" "${dotfiles_dir}/common/b" "the outside link stays ($variant)"
        assert_link_text "${test_home}/zz" "${dotfiles_dir}/common/z" "links after the change stay ($variant)"
    done
}

test_legacy_links_unlink_error_stops_and_reports() {
    local tmpdir test_home dotfiles_dir output status=0
    if [[ $(id -u) -eq 0 ]]; then
        skip_test "running as root: a read-only directory cannot make unlink fail"
        return 0
    fi
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/common" "${test_home}/readonly" "${test_home}/zz"
    write_dotfiles_config "$test_home" "$dotfiles_dir"
    ln -s "${dotfiles_dir}/common/a" "${test_home}/.a"
    ln -s "${dotfiles_dir}/common/b" "${test_home}/readonly/.b"
    ln -s "${dotfiles_dir}/common/c" "${test_home}/zz/.c"
    chmod 555 "${test_home}/readonly"
    output=$(legacy_envmaker "$test_home" --yes del </dev/null 2>&1) || status=$?
    chmod 755 "${test_home}/readonly"
    [[ $status -ne 0 ]] || fail "del must stop nonzero on an unlink error"
    assert_contains "$output" "del stopped at ${test_home}/readonly/.b: cannot unlink" "del must name the failed unlink"
    assert_contains "$output" "removed 1 of 3 link(s) before stopping:" "del must account for removed links"
    assert_contains "$output" "  ${test_home}/.a" "del must list the removed link"
    assert_absent "${test_home}/.a" "the link before the failure is removed"
    assert_link_text "${test_home}/readonly/.b" "${dotfiles_dir}/common/b" "the failed link stays"
    assert_link_text "${test_home}/zz/.c" "${dotfiles_dir}/common/c" "links after the failure are not attempted"
}

test_legacy_links_stack_ownership_refuses_override() {
    local tmpdir test_home home_physical dotfiles_dir state output status
    tmpdir="$(mktemp -d "$TMPDIR/case.XXXXXX")"
    test_home="${tmpdir}/home"
    dotfiles_dir="${tmpdir}/dotfiles"
    mkdir -p "${dotfiles_dir}/common" "${test_home}/.local/state"
    home_physical=$(cd "$test_home" && pwd -P)
    state="${home_physical}/.local/state/envmaker"
    mkdir -m 700 "$state"
    # An applied stack generation owns this home (see bin/Envmaker/TargetGuard.pm).
    printf '{"generation":1,"state_dir":"%s","target_root":"%s"}\n' "$state" "$home_physical" > "${state}/applied.json"
    printf '{"owner_state":"%s","target":"%s"}\n' "$state" "$home_physical" > "${test_home}/.envmaker-owner.json"
    : > "${test_home}/.envmaker-lock"
    chmod 600 "${test_home}/.envmaker-lock"
    ln -s "${dotfiles_dir}/common/.keeprc" "${test_home}/.keeprc"

    for preview in "" --dry-run; do
        status=0
        output=$(legacy_envmaker "$test_home" --yes ${preview:+"$preview"} --dotfiles-dir "$dotfiles_dir" del </dev/null 2>&1) || status=$?
        [[ $status -ne 0 ]] || fail "legacy del ${preview} must be refused while a stack owns HOME"
        assert_contains "$output" "Stack owns this target" "the refusal must name stack ownership"
        assert_not_contains "$output" "Links to remove:" "the refusal must come before the scan"
    done
    assert_link_text "${test_home}/.keeprc" "${dotfiles_dir}/common/.keeprc" "a refused del must not unlink"
}

if [[ $# -gt 0 ]]; then
    if [[ "$1" == --help || "$1" == -h ]]; then
        printf 'Usage: bash tests/envmaker_regression.sh [--section legacy-links | test_function ...]\nNo arguments runs the full regression gate.\n'
        exit 0
    fi
    if [[ "$1" == --section ]]; then
        [[ $# -eq 2 && "$2" == legacy-links ]] || fail "Unknown section: ${2:-}"
        set -- "${LEGACY_LINK_TESTS[@]}"
    fi
    passed_count=0
    skipped_count=0
    for test_case in "$@"; do
        case "$test_case" in
            test_*) declare -F "$test_case" >/dev/null || fail "Unknown test: $test_case" ;;
            *) fail "Expected a test_ function: $test_case" ;;
        esac
        "$test_case"
        if test_was_skipped "$test_case"; then
            skipped_count=$((skipped_count + 1))
        else
            printf 'PASS %s\n' "$test_case"
            passed_count=$((passed_count + 1))
        fi
    done
    printf '%s passed, %s skipped\n' "$passed_count" "$skipped_count"
    exit 0
fi

test_legacy_cli_output_formats
test_stack_cli_output_formats
test_debug_does_not_imply_dry_run
test_config_file_sets_dotfiles_directory
test_dotfiles_directory_argument_is_required_without_config
test_dotfiles_directory_argument_sets_dotfiles_directory
test_backup_scan_recursively_checks_nested_package_files
test_backup_hard_link_unavailable
test_backup_creates_no_clobber_link
test_backup_rechecks_source_before_unlink
test_restow_preserves_files_reached_through_folded_directory_symlinks
test_restow_unfolds_directory_symlink_owned_by_another_part
test_restow_does_not_fold_new_directories
test_non_interactive_without_yes_aborts_with_error
test_non_interactive_with_yes_and_batch_flags
test_restow_reports_only_changes
test_verbose_flag_restores_full_output
test_stow_reports_linked_files_in_normal_mode
test_restow_reports_no_changes_for_synced_tree
test_delete_reports_unlinked_files
test_report_link_changes_flags_unlink_outside_delete_and_detects_relink
test_restow_never_prompts_for_confirmation
test_confirm_continue_helper_directly
test_del_non_interactive_without_and_with_yes
test_post_stow_hooks_run_after_real_stow_only
test_failing_post_stow_hook_warns_but_preserves_stow_status
test_checkout_registration_applies_only
test_checkout_registration_missing_and_symlinked_registry
test_checkout_registration_preserves_replacement
test_checkout_registration_preserves_in_place_edit
test_checkout_registration_cleans_staging_on_signals
test_checkout_registration_cleans_staging_on_io_errors
test_checkout_registration_preserves_staging_replacement
test_checkout_registration_preserves_dispositions_and_registry_cases
test_completion_import_keeps_shellinclude_real_in_fresh_home
test_completion_import_unfolds_fold_owned_by_another_package
test_completion_import_refuses_external_directory_symlink
test_completion_import_refuses_regular_file_conflict
test_completion_import_stops_before_stow_on_inspection_failure
test_completion_import_cleans_up_when_preparation_is_interrupted
test_restow_stops_before_stow_on_inspection_failure
test_restow_cleans_up_temp_files_when_stow_fails
test_restow_cleans_up_first_snapshot_when_second_allocation_fails
test_create_temp_file_registers_path_on_sigterm
test_create_temp_file_survives_signal_to_allocator
test_release_temp_file_preserves_registry_on_sigterm
test_restow_cleans_up_temp_files_on_sigterm
test_non_zero_exit_omits_err_trap_trace
test_execstow_reports_conflicts_of_all_parts_in_one_run
test_execstow_stops_at_a_conflict_with_an_earlier_part
test_restow_reports_blockers_next_to_pending_backup_and_unfold
test_restow_check_follows_nested_unfolds
test_execstow_honors_stowrc_ignore_patterns
test_execstow_maps_dotfiles_like_stow
test_restow_honors_ignore_file_installed_by_an_earlier_part
test_restow_reports_backup_name_collisions
test_restow_after_an_earlier_part_replaced_its_fold
test_execstow_checks_symlinked_parts
test_execstow_stops_when_a_part_cannot_be_listed
test_restow_reports_settings_files_the_preparation_would_move
test_execstow_preserves_settings_symlink_chains
test_restow_unfolds_one_nested_fold_for_two_packages
test_unfold_keeps_fold_entries_the_incoming_part_ignores
test_execstow_summary_after_a_failed_stow_call
test_prepare_never_walks_through_refused_ancestor
test_execstow_creates_and_backs_up_only_below_real_directories
test_prepare_skips_paths_stow_ignores
test_prepare_resolves_links_physically_and_keeps_exact_text
test_prepare_stops_before_stow_when_an_intermediate_directory_is_inaccessible
test_prepare_refuses_occupied_destination_and_rechecks_the_link
test_prepare_reports_removed_link_after_replacement_race
test_prepare_reports_no_removed_link_outside_the_window
test_prepare_publishes_replacement_with_umask_mode
for test_case in "${LEGACY_LINK_TESTS[@]}"; do
    "$test_case"
done

bash "${REPO_ROOT}/tests/source_registry_regression.sh"
perl "${REPO_ROOT}/tests/overlay_planner_regression.pl"
perl "${REPO_ROOT}/tests/overlay_state_regression.pl"
perl "${REPO_ROOT}/tests/removal_ledger_test.pl"
perl "${REPO_ROOT}/tests/migrate_names_regression.pl"
bash "${REPO_ROOT}/tests/init_repo_regression.sh"
bash "${REPO_ROOT}/tests/add_zsh_completion_regression.sh"
bash "${REPO_ROOT}/tests/remove_function_keyword_regression.sh"
bash "${REPO_ROOT}/tests/convert_aliases_to_functions_regression.sh"

python3 -B "${REPO_ROOT}/tests/fixture_lifecycle_test.py"

echo "envmaker regression tests passed"
