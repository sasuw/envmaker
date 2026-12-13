#!/usr/bin/env bash

set -e
set -o functrace
real_lineno=0
last_lineno=0

function handle_error {
    local retval=$?
    local line=${last_lineno:-$1}
    echo "Failed at $line: $BASH_COMMAND" >&2
    echo "Trace: " "$@" >&2
    exit $retval
}
if (( ${BASH_VERSION%%.*} <= 3 )) || [[ ${BASH_VERSION%.*} = 4.0 ]]; then
        trap '[[ $FUNCNAME = handle_error ]] || { last_lineno=$real_lineno; real_lineno=$LINENO; }' DEBUG
fi
trap 'handle_error $LINENO ${BASH_LINENO[@]}' ERR

ENVMAKER_TEMP_FILES=()
ENVMAKER_ALLOCATING_TEMP_FILE=0
ENVMAKER_PENDING_SIGNAL_STATUS=0

cleanup_temp_files() {
    local tmp_file

    trap - ERR EXIT HUP INT TERM
    if ((${#ENVMAKER_TEMP_FILES[@]} > 0)); then
        for tmp_file in "${ENVMAKER_TEMP_FILES[@]}"; do
            if [[ -n "$tmp_file" ]]; then
                rm -f -- "$tmp_file" || true
            fi
        done
    fi
    ENVMAKER_TEMP_FILES=()
    return 0
}

handle_termination_signal() {
    local sig_rc=$1

    if ((ENVMAKER_ALLOCATING_TEMP_FILE)); then
        ENVMAKER_PENDING_SIGNAL_STATUS=$sig_rc
        return 0
    fi
    trap - ERR
    exit "$sig_rc"
}

trap cleanup_temp_files EXIT
trap 'handle_termination_signal 129' HUP
trap 'handle_termination_signal 130' INT
trap 'handle_termination_signal 143' TERM

create_temp_file() {
    local result_var="$1"
    local tmp_file
    local rc=0

    # Keep the allocator alive through pathname capture, then register the
    # exact path before the parent honors a pending termination signal.
    ENVMAKER_ALLOCATING_TEMP_FILE=1
    tmp_file=$(
        trap '' HUP INT TERM
        exec mktemp
    ) || rc=$?
    if [[ $rc -eq 0 ]]; then
        ENVMAKER_TEMP_FILES+=("$tmp_file")
    fi
    ENVMAKER_ALLOCATING_TEMP_FILE=0
    if ((ENVMAKER_PENDING_SIGNAL_STATUS)); then
        handle_termination_signal "$ENVMAKER_PENDING_SIGNAL_STATUS"
    fi
    if [[ $rc -ne 0 ]]; then
        return "$rc"
    fi
    printf -v "$result_var" '%s' "$tmp_file"
}

release_temp_file() {
    local target="$1"
    local remaining=()
    local tmp_file

    [[ -n "$target" ]] || return 0
    rm -f -- "$target" || true
    if ((${#ENVMAKER_TEMP_FILES[@]} > 0)); then
        for tmp_file in "${ENVMAKER_TEMP_FILES[@]}"; do
            if [[ "$tmp_file" != "$target" ]]; then
                remaining+=("$tmp_file")
            fi
        done
    fi
    if ((${#remaining[@]} > 0)); then
        ENVMAKER_TEMP_FILES=("${remaining[@]}")
    else
        ENVMAKER_TEMP_FILES=()
    fi
}

usage() {
    cat <<'EOF'
Usage: ./envmaker.sh [--json] [--debug|-d] [--verbose|-v] [--dry-run|-n] [--yes|-y|--batch|-b] [--dotfiles-dir PATH | --source ID=PATH ...] <function> [args...]

Dotfiles directory:
  Read from $XDG_CONFIG_HOME/envmaker/config, or
  ~/.config/envmaker/config when XDG_CONFIG_HOME is not set.
  The config may contain dotfiles_dir=/path/to/dotfiles, or just the path.
  If no config file exists, pass --dotfiles-dir PATH.
  init PATH does not read this config or require --dotfiles-dir.

Options:
  --yes, -y, --batch, -b  Skip interactive confirmation prompts
  --dry-run, -n           Simulate actions without making changes
  --json                  Print one JSON result on stdout instead of text
  --debug, -d             Enable debug output
  --verbose, -v           Show discovery/processing output (rule matches,
                          package list, stow invocations) that normal mode
                          keeps quiet
  --dotfiles-dir PATH     Override dotfiles repository directory (legacy mode)
  --source ID=PATH        Ordered sources, lowest priority first; replaces config
                          source.ID=PATH entries. Later sources win whole files.
  --help, -h              Show this help

Functions:
  init PATH                 Initialize a fresh dotfiles Git repository
  listdirs
  plan                      Read-only stack winner plan
  explain TARGET            Selected/shadowed stack owners
  execstow stow|restow|delete
  del
  migrate --from SOURCE_ID   Migrate exact direct/folded links; preview with -n
  migrate-names             Migrate legacy dotfiletracker config, state, and locks to envmaker
  recover inspect|resume|restore  Recover a recorded pending operation
  recover rebind-device OLD_DEVICE FILESYSTEM_UUID
                            Refresh a legacy receipt after device renumbering; preview with -n
  ls
EOF
}

init_repo() {
    local destination
    local existing_entry
    local template_dir="${script_dir}/templates/dotfiles"
    local dependency
    local part
    local usage='Usage: ./envmaker.sh [--json] [--dry-run|-n] init PATH'

    if [[ $# -eq 1 && ( "$1" == --help || "$1" == -h ) ]]; then
        printf '%s\n' "$usage" \
            'Create common/, parts/, rules/, and setup documentation in a new or empty Git repository.' \
            'Existing destinations may contain only .git. No home links or configuration are changed.'
        return 0
    fi
    if [[ $# -ne 1 || -z "$1" || "$1" == -* || -n "$DOTFILES_DIR_ARG" ]]; then
        printf '%s\n' "$usage (use PATH instead of --dotfiles-dir)" >&2
        return 1
    fi
    for dependency in git find mkdir cp; do
        if ! command -v "$dependency" >/dev/null 2>&1; then
            printf 'envmaker.sh: init requires %s\n' "$dependency" >&2
            return 1
        fi
    done

    set_expanded_home_path "$1"
    destination=$expanded_home_path
    # Prefix relative paths so utility arguments cannot be interpreted as options.
    [[ "$destination" == /* ]] || destination="$PWD/$destination"
    if [[ -L "$destination" || ( -e "$destination" && ! -d "$destination" ) ]]; then
        printf 'envmaker.sh: init destination must be a directory, not a file or symlink: %s\n' "$destination" >&2
        return 1
    fi
    if [[ -d "$destination" ]]; then
        existing_entry=$(find "$destination" -mindepth 1 -maxdepth 1 ! -name .git -print -quit) || return 1
        if [[ -n "$existing_entry" ]]; then
            printf 'envmaker.sh: init destination must be empty except for .git: %s\n' "$destination" >&2
            return 1
        fi
    fi
    if [[ -e "$destination/.git" || -L "$destination/.git" ]]; then
        if ! git -C "$destination" rev-parse --git-dir >/dev/null 2>&1; then
            printf 'envmaker.sh: invalid Git repository: %s\n' "$destination" >&2
            return 1
        fi
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        if [[ $JSON_MODE -eq 1 ]]; then
            cli_result=("$destination")
        else
            printf 'Would initialize dotfiles repository at %s (common/, parts/, rules/, README.md, docs/getting_started.md).\n' "$destination"
        fi
        return 0
    fi

    mkdir -p "$destination/common" "$destination/parts" "$destination/rules" "$destination/docs" || return 1
    cp "$template_dir/README.md" "$destination/README.md" || return 1
    cp "$template_dir/docs/getting_started.md" "$destination/docs/getting_started.md" || return 1
    for part in common parts rules; do
        cp "$template_dir/$part/.gitkeep" "$destination/$part/.gitkeep" || return 1
    done
    if [[ ! -e "$destination/.git" ]]; then
        if ! git init --quiet "$destination"; then
            printf 'envmaker.sh: Git initialization failed: %s\n' "$destination" >&2
            return 1
        fi
    fi
    if [[ $JSON_MODE -eq 1 ]]; then
        cli_result=("$destination")
    else
        printf 'Initialized dotfiles repository at %s\n' "$destination"
    fi
}

debugEcho() {
	if [[ $DEBUG_MODE -eq 1 ]]; then
		echo "$1"
	fi
}

# Discovery/processing output (rule matches, package listing, stow
# invocations) that normal mode keeps quiet, but --debug, --verbose, and
# --dry-run all restore -- --dry-run because its whole point is preview.
verbose_enabled() {
	[[ $DEBUG_MODE -eq 1 || $VERBOSE_MODE -eq 1 || $DRY_RUN -eq 1 ]]
}

trim_whitespace() {
    local value="$1"

    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

strip_optional_quotes() {
    local value="$1"

    if [[ ${#value} -ge 2 && "$value" == \"*\" && "$value" == *\" ]]; then
        value="${value:1:${#value}-2}"
    elif [[ ${#value} -ge 2 && "$value" == \'*\' && "$value" == *\' ]]; then
        value="${value:1:${#value}-2}"
    fi

    printf '%s' "$value"
}

# Sets expanded_home_path. It does not print: a command substitution would
# drop trailing newlines, and a path must keep every byte.
set_expanded_home_path() {
    local path="$1"

    case "$path" in
        "~" | '$HOME' | '${HOME}')
            expanded_home_path=$HOME
            ;;
        "~/"*)
            expanded_home_path="$HOME/${path#"~/"}"
            ;;
        '$HOME/'*)
            expanded_home_path="$HOME/${path#'$HOME/'}"
            ;;
        '${HOME}/'*)
            expanded_home_path="$HOME/${path#'${HOME}/'}"
            ;;
        *)
            expanded_home_path=$path
            ;;
    esac
}

envmaker_config_path() {
    printf '%s/envmaker/config\n' "${XDG_CONFIG_HOME:-"$HOME/.config"}"
}

read_dotfiles_dir_from_config() {
    dft_read_legacy_config
}

configure_dotfile_dir() {
    local dotfiles_dir_arg="$1"
    local config_file
    local configured_dir

    config_file=$(envmaker_config_path)

    if [[ -n "$dotfiles_dir_arg" ]]; then
        configured_dir="$dotfiles_dir_arg"
    else
        if ! configured_dir=$(read_dotfiles_dir_from_config "$config_file"); then
            echo "Dotfiles directory is not configured." >&2
            echo "Create $config_file with dotfiles_dir=/path/to/dotfiles, or pass --dotfiles-dir PATH." >&2
            exit 1
        fi
    fi

    # No command substitution from here on: the root keeps trailing newlines.
    set_expanded_home_path "$configured_dir"
    configured_dir=$expanded_home_path
    if [[ -z "$configured_dir" ]]; then
        echo "Dotfiles directory is empty." >&2
        echo "Set dotfiles_dir in $config_file, or pass --dotfiles-dir PATH." >&2
        exit 1
    fi

    # dotfile_dir is the one resolved root (dft_resolve_path, shared with the
    # completion importer): discovery, Stow and the ls/del scan all get this
    # value, so they cannot pick different directories. The configured
    # spelling only names the alias that ls and del skip, and still matches
    # stale links.
    dotfile_dir_configured=$configured_dir
    dotfile_dir_entered=1
    if dft_resolve_path "$configured_dir"; then
        dotfile_dir=$DFT_RESOLVED_PATH
    else
        # Neither the directory nor its parent can be entered, so there is
        # nothing to discover or stow. ls and del can still match stale links
        # by the configured spelling.
        dotfile_dir_entered=0
        dotfile_dir=$configured_dir
        if [[ "$dotfile_dir" != /* ]] && dft_resolve_path .; then
            dotfile_dir="${DFT_RESOLVED_PATH%/}/$dotfile_dir"
        fi
    fi
    dotfile_parts_dir="$dotfile_dir/parts"
    rules_dir="${dotfile_dir}/rules"
}

# Discovery and Stow run only in a root that dft_resolve_path could enter.
require_dotfile_dir() {
    [[ $dotfile_dir_entered -eq 1 ]] && return 0
    echo "Dotfiles directory not found or not accessible: $dotfile_dir_configured" >&2
    exit 1
}

resolve_symlink_target() {
    local link_path="$1"
    local target

    target=$(readlink "$link_path") || return 1
    if [[ "$target" != /* ]]; then
        target="$(dirname "$link_path")/$target"
    fi

    dft_resolve_path "$target" || return 1
    printf '%s\n' "$DFT_RESOLVED_PATH"
}

# The one walk behind legacy ls, del --dry-run and del:
# every symlink below HOME whose own link text lies under the configured root.
# Writes NUL-separated records (identity, path, relative path, link text) to
# stdout and fails on an incomplete scan, an ambiguous root, or a link whose
# text it does not resolve (any ".." other than the leading ones of a relative
# text, status 5). The scan
# gets the resolved root explicitly and refuses to run, before it reads HOME,
# when the configured path has a "." or ".." component or names another directory.
# listdirs and execstow do not refuse such a spelling: they only use the one
# resolved directory.
list_stowed_links() {
    perl "${script_dir}/bin/legacy_links.pl" scan "$HOME" "$dotfile_dir_configured" "$dotfile_dir"
}

# The one unlink boundary for legacy del: rechecks each recorded parent path
# and link identity right before unlinking, and stops at the first change.
remove_stowed_links() {
    perl "${script_dir}/bin/legacy_links.pl" unlink "$HOME" "$1"
}

# Reads paths from the scanned records for display or JSON serialization.
print_stowed_link_paths() {
    local link_path _
    stowed_link_count=0
    # Fields: identity, path, relative path, link text; only the path is shown.
    while IFS= read -r -d '' _ && IFS= read -r -d '' link_path &&
        IFS= read -r -d '' _ && IFS= read -r -d '' _; do
        if [[ $JSON_MODE -eq 1 ]]; then
            cli_result+=("$link_path")
        fi
        if [[ $JSON_MODE -eq 0 || "${2:-}" == remove ]]; then
            printf '%s\n' "$link_path"
        fi
        stowed_link_count=$((stowed_link_count + 1))
    done < "$1"
}

# Before each Stow call, one shared walk (bin/stow_prepare.pl through
# dft_prepare_legacy_stow in bin/stow_bridge.sh, also used by
# util/add-zsh-completion.sh) prepares the target. Stow can unfold only a
# folded directory symlink that belongs to the Stow directory of the current
# call, and envmaker runs one Stow call per part, so the walk replaces a link
# folded into another part with a real directory of per-entry links. It also
# creates missing target directories for "stow" and moves conflicting regular
# files aside as .orig backups. It follows only real target directories and the
# package paths Stow visits, and fails before Stow on any inspection or
# replacement error.
FOLDED_LINKS_FOUND=0
BACKUP_CONFLICTS_FOUND=0

prepare_stow_targets() {
	local stow_dir="$1"
	local create_dirs="$2"
	local report=""
	local line

	shift 2
	FOLDED_LINKS_FOUND=0
	BACKUP_CONFLICTS_FOUND=0
	create_temp_file report || return $?
	if ! dft_prepare_legacy_stow "$dotfile_dir" "$stow_dir" "$HOME" "$DRY_RUN" "$create_dirs" 1 "$report" "$@"; then
		release_temp_file "$report"
		return 1
	fi
	while IFS= read -r line; do
		case "$line" in
			folded=*) FOLDED_LINKS_FOUND=${line#folded=} ;;
			backups=*) BACKUP_CONFLICTS_FOUND=${line#backups=} ;;
		esac
	done < "$report"
	release_temp_file "$report"
}

# Sets part_packages to the package directories of the current directory (a
# selected part, already entered), in the order find lists them: the packages
# of that part's Stow call. Fails when the listing fails.
part_packages=()
list_part_packages() {
	local listing=""
	local package_dir
	local status=0

	part_packages=()
	create_temp_file listing || return $?
	find . -mindepth 1 -maxdepth 1 -type d -print0 > "$listing" || status=$?
	if [[ $status -ne 0 ]]; then
		release_temp_file "$listing"
		return "$status"
	fi
	while IFS= read -r -d '' package_dir; do
		part_packages+=("${package_dir##*/}")
	done < "$listing"
	release_temp_file "$listing"
}

# Conflict check of one stow or restow call, run in the
# entered part directory right before that part changes anything:
# dft_check_legacy_stow (bin/stow_prepare.pl --check) previews the part's
# preparation and plans its Stow call with Stow's own planner and the options
# the real call reads. It prints every conflict of the part and sets
# PART_CONFLICTS_FOUND. Returns non-zero when a target path could not be
# inspected. It changes nothing.
PART_CONFLICTS_FOUND=0
check_part_conflicts() {
	local stowcmd="$1"
	local stow_dir
	local report=""
	local line

	shift
	PART_CONFLICTS_FOUND=0
	stow_dir=$(pwd -P) || return 1
	create_temp_file report || return $?
	if ! dft_check_legacy_stow "$dotfile_dir" "$stow_dir" "$HOME" "$stowcmd" 1 "$report" "$@"; then
		release_temp_file "$report"
		return 1
	fi
	while IFS= read -r line; do
		case "$line" in
			conflicts=*) PART_CONFLICTS_FOUND=${line#conflicts=} ;;
		esac
	done < "$report"
	release_temp_file "$report"
}

# True when the target path currently resolves (through symlinks, including
# folded directory symlinks) to exactly this package entry. -ef compares the
# physical inode, so folding depth does not matter.
target_matches_package_entry() {
	local target_path="$1"
	local package_entry="$2"

	[[ -e "$target_path" && "$target_path" -ef "$package_entry" ]]
}

snapshot_link_states() {
	local snapshot_file="$1"
	local package_name
	local package_entry
	local relative_target_path
	local target_path
	local snapshot_lines=""

	shift
	for package_name in "$@"; do
		while IFS= read -r -d '' package_entry; do
			# Cheap ".stow-local-ignore" leaf check (avoids forking basename
			# per file, which dominated runtime on large trees).
			if [[ "$package_entry" == */.stow-local-ignore ]]; then
				continue
			fi
			relative_target_path="${package_entry#./"$package_name"/}"
			target_path="$HOME/$relative_target_path"
			if target_matches_package_entry "$target_path" "$package_entry"; then
				# The package-entry path itself is a stable, unique identity
				# for the "which package file is this linked to" comparison,
				# since both snapshots are taken from the same working
				# directory -- no need to canonicalize it (that forked
				# dirname/basename/pwd per file and dominated runtime on
				# large trees).
				snapshot_lines+="${target_path}"$'\t'"linked:${package_entry}"$'\n'
			else
				snapshot_lines+="${target_path}"$'\t'"unlinked"$'\n'
			fi
		done < <(find "./$package_name" -mindepth 1 ! -type d -print0)
	done
	printf '%s' "$snapshot_lines" > "$snapshot_file"
}

report_link_changes() {
	local before_file="$1"
	local after_file="$2"
	local stowcmd="$3"
	local target_path
	local before_state
	local after_target_path
	local after_state
	local after_target_paths=()
	local after_states=()
	local i
	local matched_after_state

	# Read the after-snapshot into parallel arrays once, then look each
	# before-snapshot target up by linear scan. Avoids forking awk (or any
	# other external process) to do the before/after join; a linear scan is
	# fine because both snapshots enumerate the same small per-directory
	# package file set, not the whole tree.
	while IFS=$'\t' read -r after_target_path after_state; do
		after_target_paths+=("$after_target_path")
		after_states+=("$after_state")
	done < "$after_file"

	while IFS=$'\t' read -r target_path before_state; do
		matched_after_state=""
		for ((i = 0; i < ${#after_target_paths[@]}; i++)); do
			if [[ "${after_target_paths[i]}" == "$target_path" ]]; then
				matched_after_state="${after_states[i]}"
				break
			fi
		done
		[[ -n "$matched_after_state" ]] || matched_after_state="$before_state"

		if [[ "$before_state" == "$matched_after_state" ]]; then
			continue
		fi
		if [[ "$matched_after_state" == "unlinked" ]]; then
			if [[ "$stowcmd" == "delete" ]]; then
				echo "Unlinked ${bold}${target_path}${boldend}"
			else
				echo "Unlinked ${bold}${target_path}${boldend} (unexpected outside delete)"
			fi
		elif [[ "$before_state" == "unlinked" ]]; then
			echo "Linked ${bold}${target_path}${boldend}"
		else
			echo "Relinked ${bold}${target_path}${boldend}"
		fi
		changed_file_count=$((changed_file_count + 1))
	done < "$before_file"
}

DEBUG_MODE=0
VERBOSE_MODE=0
DRY_RUN=0
JSON_MODE=0
ASSUME_YES="${ASSUME_YES:-0}"
ORIGINAL_ARGS=("$@")
DOTFILES_DIR_ARG=""
DOTFILES_DIR_GIVEN=0
SOURCE_ARGS=()

while (($# > 0)); do
    case "$1" in
        --debug|-d)
            DEBUG_MODE=1
            shift
            ;;
        --verbose|-v)
            VERBOSE_MODE=1
            shift
            ;;
        --dry-run|-n)
            DRY_RUN=1
            shift
            ;;
        --json)
            JSON_MODE=1
            shift
            ;;
        --yes|-y|--batch|-b)
            ASSUME_YES=1
            shift
            ;;
        --source)
            shift
            if (($# == 0)); then
                printf 'Missing value for --source ID=PATH\n' >&2
                exit 1
            fi
            SOURCE_ARGS+=("$1")
            shift
            ;;
        --source=*)
            SOURCE_ARGS+=("${1#*=}")
            shift
            ;;
        --dotfiles-dir|--dotfile-dir)
            DOTFILES_DIR_GIVEN=1
            shift
            if (($# == 0)); then
                echo "Missing value for --dotfiles-dir" >&2
                usage >&2
                exit 1
            fi
            DOTFILES_DIR_ARG="$1"
            shift
            ;;
        --dotfiles-dir=*|--dotfile-dir=*)
            DOTFILES_DIR_GIVEN=1
            DOTFILES_DIR_ARG="${1#*=}"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
        *)
            break
            ;;
    esac
done

if [[ $DOTFILES_DIR_GIVEN -eq 1 && ${#SOURCE_ARGS[@]} -gt 0 ]]; then
    printf 'Cannot combine --source with --dotfiles-dir\n' >&2
    exit 1
fi

announce_modes() {
    if [[ $DEBUG_MODE -eq 1 ]]; then echo "Debug mode on"; fi
    if [[ $DRY_RUN -eq 1 ]]; then echo "Running in dry run mode, no real changes are made."; fi
    return 0
}

if [[ "${1:-}" == plan || "${1:-}" == explain || "${1:-}" == recover || "${1:-}" == migrate || "${1:-}" == ls ]]; then
    announce_modes >&2
elif [[ "${1:-}" != execstow && "${1:-}" != del ]]; then
    if [[ $JSON_MODE -eq 1 ]]; then announce_modes >&2; else announce_modes; fi
fi

if (($# == 0)); then
    usage >&2
    exit 1
fi

script_dir=$(CDPATH='' cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

# Shell commands put result fields in cli_result. In JSON mode, progress and
# external command output go to stderr, and only the encoder writes to stdout.
run_shell_output() {
    local command_name=$1 handler=$2 rc
    shift 2
    if [[ $JSON_MODE -eq 0 ]] ||
        [[ ( "$command_name" == init || "$command_name" == migrate-names ) &&
            $# -eq 1 && ( "$1" == --help || "$1" == -h ) ]]; then
        "$handler" "$@"
        return $?
    fi
    if ! command -v perl >/dev/null 2>&1; then
        printf 'envmaker.sh: --json requires Perl\n' >&2
        return 1
    fi
    local cli_result=()
    "$handler" "$@" >&2
    rc=$?
    [[ $rc -eq 0 ]] || return "$rc"
    # Keep path records in the pipe so large inventories do not hit ARG_MAX.
    {
        if [[ ${#cli_result[@]} -gt 0 ]]; then
            printf '%s\0' "${cli_result[@]}"
        fi
    } | perl -I "${script_dir}/bin" -MEnvmaker::CLIOutput -e 'Envmaker::CLIOutput::shell_result()' -- "$command_name" "$DRY_RUN"
}

# Internal overlay helpers default to JSON for callers outside this CLI.
run_overlay_output() {
    local format=text
    [[ $JSON_MODE -eq 0 ]] || format=json
    DFT_CLI_OUTPUT="$format" "$@"
}

if [[ "$1" == init ]]; then
    if [[ ${#SOURCE_ARGS[@]} -gt 0 ]]; then
        printf 'init PATH does not accept --source\n' >&2
        exit 1
    fi
    shift
    run_shell_output init init_repo "$@"
    exit $?
fi

# Recovery uses recorded state and never requires available source checkouts.
if [[ "$1" == recover ]]; then
    shift
    if [[ $DRY_RUN -eq 1 && "${1:-}" != inspect && "${1:-}" != rebind-device ]]; then
        printf 'Recovery resume/restore does not accept --dry-run; use recover inspect for a read-only report.\n' >&2
        exit 1
    fi
    recovery_rc=0
    if [[ "${1:-}" == rebind-device ]]; then
        shift
        run_overlay_output perl "${script_dir}/bin/overlay_recover.pl" - - rebind-device "$DRY_RUN" "$@" || recovery_rc=$?
    elif [[ "${1:-}" == inspect || "${1:-}" == --help || "${1:-}" == -h || $# -eq 0 ]]; then
        run_overlay_output perl "${script_dir}/bin/overlay_recover.pl" - - "$@" || recovery_rc=$?
    else
        source "${script_dir}/bin/source_registry.sh"
        source "${script_dir}/bin/stow_bridge.sh"
        run_overlay_output dft_stow_run "/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow" overlay_recover.pl "$@" || recovery_rc=$?
    fi
    exit "$recovery_rc"
fi

source "${script_dir}/bin/common.sh"
source "${script_dir}/bin/source_registry.sh"
source "${script_dir}/bin/discovery.sh"
source "${script_dir}/bin/stow_bridge.sh"
source "${script_dir}/bin/mutation_guard.sh"

migrate_names() {
    local config_home="${XDG_CONFIG_HOME:-"$HOME/.config"}"
    local state_home="${XDG_STATE_HOME:-"$HOME/.local/state"}"
    local old_config="${config_home}/dotfiletracker/config"
    local new_config="${config_home}/envmaker/config"
    local old_state="${state_home}/dotfiletracker"
    local old_lock="${HOME}/.dotfiletracker-lock"
    local old_owner="${HOME}/.dotfiletracker-owner.json"
    local has_old=0 path
    local reapply_mode="none" config_error=""
    local parse_rc=0 parse_err=""
    local report_file="" line reapply=0 migrated=0
    local stow_exec="/opt/stow-${STOW_VERSION:-2.4.1}/bin/stow"
    local rc=0
    local reapply_args=() source_arg
    local usage='Usage: ./envmaker.sh [--json] [--dry-run|-n] [--yes|-y|--batch|-b] [--dotfiles-dir PATH | --source ID=PATH ...] migrate-names'

    if [[ $# -eq 1 && ( "$1" == --help || "$1" == -h ) ]]; then
        printf '%s\n' "$usage" \
            'Migrate legacy dotfiletracker configuration, state, lock, and ownership files to envmaker names.' \
            'In stack mode, removes links owned by the legacy generation before reapplying under envmaker names.' \
            'Refuses on a held legacy lock, an unfinished legacy operation, or conflicting old/new paths.'
        return 0
    fi
    if [[ $# -ne 0 ]]; then
        printf '%s\n' "$usage" >&2
        return 1
    fi

    for path in "$old_config" "$old_state" "$old_lock" "$old_owner"; do
        if [[ -e "$path" || -L "$path" ]]; then
            has_old=1
            break
        fi
    done
    if [[ $has_old -eq 0 ]]; then
        if [[ $JSON_MODE -eq 1 ]]; then
            cli_result=(1 0 0)
        else
            printf 'No legacy dotfiletracker paths found; nothing to migrate.\n'
        fi
        return 0
    fi

    if [[ $DOTFILES_DIR_GIVEN -eq 1 ]]; then
        reapply_mode=legacy
        set_expanded_home_path "$DOTFILES_DIR_ARG"
        if ! dft_resolve_path "$expanded_home_path" || [[ ! -d "$DFT_RESOLVED_PATH" ]]; then
            config_error="Dotfiles directory not found or not accessible: $DOTFILES_DIR_ARG"
        fi
    elif [[ ${#SOURCE_ARGS[@]} -gt 0 ]]; then
        if parse_err=$(dft_load_registry_from_file "$new_config" "" "${SOURCE_ARGS[@]}" 2>&1); then
            reapply_mode=stack
        else
            config_error=${parse_err#envmaker: }
            [[ -n "$config_error" ]] || config_error="Invalid --source configuration"
        fi
    else
        local config_to_check=""
        if [[ -f "$old_config" && ! -L "$old_config" ]]; then
            config_to_check="$old_config"
        elif [[ -f "$new_config" && ! -L "$new_config" ]]; then
            config_to_check="$new_config"
        fi
        if [[ -n "$config_to_check" ]]; then
            create_temp_file parse_err || return $?
            parse_rc=0
            dft_load_registry_from_file "$config_to_check" "" 2>"$parse_err" || parse_rc=$?
            if [[ $parse_rc -eq 0 ]]; then
                reapply_mode="$DFT_MODE"
                if [[ "$reapply_mode" == legacy ]]; then
                    set_expanded_home_path "$DFT_LEGACY_ROOT"
                    if ! dft_resolve_path "$expanded_home_path" || [[ ! -d "$DFT_RESOLVED_PATH" ]]; then
                        config_error="Dotfiles directory not found or not accessible: $DFT_LEGACY_ROOT"
                    fi
                fi
            else
                config_error=$(<"$parse_err")
                config_error=${config_error#envmaker: }
                [[ -n "$config_error" ]] || config_error="Configuration file has no valid dotfiles_dir or source.* entries: $config_to_check"
            fi
            release_temp_file "$parse_err"
        fi
    fi

    if [[ $DRY_RUN -eq 0 ]]; then
        confirm_continue
    fi

    create_temp_file report_file || return $?
    rc=0
    dft_stow_run "$stow_exec" migrate_names.pl \
        --preview "$DRY_RUN" --reapply-mode "$reapply_mode" --config-error "$config_error" --report "$report_file" || rc=$?
    if [[ $rc -ne 0 ]]; then
        release_temp_file "$report_file"
        return "$rc"
    fi

    while IFS= read -r line; do
        case "$line" in
            migrated=*) migrated=${line#migrated=} ;;
            reapply=*) reapply=${line#reapply=} ;;
        esac
    done < "$report_file"
    release_temp_file "$report_file"

    if [[ $DRY_RUN -eq 0 && $migrated -eq 1 && $reapply -eq 1 ]]; then
        if [[ $DEBUG_MODE -eq 1 ]]; then reapply_args+=(--debug); fi
        if [[ $VERBOSE_MODE -eq 1 ]]; then reapply_args+=(--verbose); fi
        reapply_args+=(--yes)
        if [[ $DOTFILES_DIR_GIVEN -eq 1 ]]; then
            reapply_args+=(--dotfiles-dir "$DOTFILES_DIR_ARG")
        elif [[ ${#SOURCE_ARGS[@]} -gt 0 ]]; then
            for source_arg in "${SOURCE_ARGS[@]}"; do
                reapply_args+=(--source "$source_arg")
            done
        fi
        printf 'Reapplying dotfiles under envmaker names...\n'
        rc=0
        bash "${script_dir}/envmaker.sh" "${reapply_args[@]}" execstow stow || rc=$?
        if [[ $rc -ne 0 ]]; then
            migrate_names_reapply_hint "$rc" "${reapply_args[@]}"
            return "$rc"
        fi
    fi
    if [[ $JSON_MODE -eq 1 ]]; then
        local noop=0
        [[ $DRY_RUN -eq 1 || $migrated -eq 1 ]] || noop=1
        cli_result=("$noop" "$migrated" "$reapply")
    fi
}

# Print the single stderr hint for a failed final reapply after the name
# migration itself finished. Commands are rendered Bash-safe from the exact
# reapply arguments, so they can be copied as written.
migrate_names_reapply_hint() {
    local reapply_rc=$1 env_prefix="" recover_cmd rerun_cmd
    shift
    if [[ -n "${STOW_VERSION:-}" ]]; then
        printf -v env_prefix 'STOW_VERSION=%q ' "$STOW_VERSION"
    fi
    printf -v recover_cmd '%q ' bash "${script_dir}/envmaker.sh" recover inspect
    printf -v rerun_cmd '%q ' bash "${script_dir}/envmaker.sh" "$@" execstow stow
    printf 'envmaker.sh: migrate-names finished the name migration, but the final reapply failed (exit %s). Fix the cause; if %s%sreports a pending operation, resolve it with recover resume or recover restore; then rerun from this directory: %s%s\n' \
        "$reapply_rc" "$env_prefix" "$recover_cmd" "$env_prefix" "${rerun_cmd% }" >&2
}

if [[ "$1" == migrate-names ]]; then
    shift
    rc=0
    run_shell_output migrate-names migrate_names "$@" || rc=$?
    exit "$rc"
fi

if ! dft_reject_legacy_names; then
    exit 1
fi

# Legacy Stow changes directory while processing parts. Keep the registry
# anchored to the caller's directory even when XDG_CONFIG_HOME is relative.
checkout_registry=$(envmaker_config_path)
[[ "$checkout_registry" == /* ]] || checkout_registry="$PWD/$checkout_registry"

register_applied_checkout() {
    [[ $DRY_RUN -eq 0 ]] || return 0
    case "$1" in
        stow|restow)
            perl "${script_dir}/bin/register_checkout.pl" "$checkout_registry" "$script_dir" || :
            ;;
    esac
}

stack_command() {
    case "$1" in
        ls)
            [[ $# -eq 1 ]] || { printf 'Usage: ls\n' >&2; return 1; }
            run_overlay_output perl "${script_dir}/bin/overlay_command.pl" - - ls 1 - -
            ;;
        del|execstow)
            local action=delete stowcmd=delete
            if [[ "$1" == execstow ]]; then
                [[ $# -eq 2 ]] || { printf 'Usage: execstow stow|restow|delete\n' >&2; return 1; }
                stowcmd=$2
                case "$stowcmd" in
                    stow|restow) action=apply ;;
                    delete) ;;
                    *) printf 'Usage: execstow stow|restow|delete\n' >&2; return 1 ;;
                esac
            else
                [[ $# -eq 1 ]] || { printf 'Usage: del\n' >&2; return 1; }
            fi
            [[ "$stowcmd" == restow ]] || confirm_continue >&2
            run_overlay_output dft_overlay_command "$action" "$DRY_RUN" "$stowcmd" -
            register_applied_checkout "$stowcmd"
            ;;
        migrate)
            [[ $# -eq 3 && "$2" == --from && -n "$3" ]] || { printf 'Usage: migrate --from SOURCE_ID\n' >&2; return 1; }
            [[ $DRY_RUN -eq 1 ]] || confirm_continue >&2
            run_overlay_output dft_overlay_command migrate "$DRY_RUN" stow "$3"
            register_applied_checkout stow
            ;;
        *) dft_require_legacy; return 1 ;;
    esac
}

# Recorded inspection/deletion must not parse or discover absent sources.
if [[ $DOTFILES_DIR_GIVEN -eq 0 && ( "$1" == ls || "$1" == del || ( "$1" == execstow && "${2:-}" == delete ) ) ]]; then
    detected=0
    perl "${script_dir}/bin/overlay_command.pl" - - detect || detected=$?
    if [[ $detected -eq 0 ]]; then
        stack_command "$@"
        exit $?
    elif [[ $detected -ne 1 ]]; then
        exit "$detected"
    fi
fi
if ! dft_load_registry "$DOTFILES_DIR_ARG" "${SOURCE_ARGS[@]}"; then
    printf 'Dotfiles directory is not configured.\nCreate %s with dotfiles_dir=/path/to/dotfiles, or pass --dotfiles-dir PATH.\n' "$(envmaker_config_path)" >&2
    exit 1
fi
if [[ "$DFT_MODE" == stack ]]; then
    # Public stack commands only; internal legacy helpers cannot be dispatched.
    if [[ "$1" == listdirs ]]; then
        [[ $# -eq 1 ]] || { printf 'Usage: listdirs\n' >&2; exit 1; }
        run_shell_output listdirs list_stack_directories
        exit $?
    fi
    if [[ "$1" == plan || "$1" == explain ]]; then
        if run_overlay_output dft_overlay_plan "$@"; then
            exit 0
        else
            exit $?
        fi
    fi
    stack_command "$@"
    exit $?
fi
configure_dotfile_dir "$DFT_LEGACY_ROOT"

bold=""
boldend=""
if [[ -n "${TERM:-}" ]] && command -v tput >/dev/null 2>&1; then
	bold=$(tput bold 2>/dev/null || true)
	boldend=$(tput sgr0 2>/dev/null || true)
fi

# Temporary record file of one legacy ls or del run, removed on every exit path
# (including a declined confirmation, which exits) by cleanup_temp_files.
stowed_link_records=""
scan_stowed_links() {
	create_temp_file stowed_link_records || exit $?
	# exit, not return: a failed scan reports its own error, not the ERR trace.
	list_stowed_links > "$stowed_link_records" || exit $?
}

#removes stowed links from $HOME
function del(){
	local rc=0

	scan_stowed_links
	printf 'Links to remove:\n\n'
	print_stowed_link_paths "$stowed_link_records" remove
	echo ""
	if [[ $stowed_link_count -eq 0 ]]; then
		echo "No links managed by ${dotfile_dir} were found."
		return 0
	fi
	confirm_continue
	echo ""
	if [[ $DRY_RUN -eq 1 ]]; then
		printf 'Would remove %s managed link(s); no links were changed.\n' "$stowed_link_count"
		return 0
	fi
	remove_stowed_links "$stowed_link_records" || rc=$?
	[[ $rc -eq 0 ]] || exit "$rc"
}

declare -a directories=()

function listdirs(){
	local dir available
	require_dotfile_dir
	find_matching_directories "$dotfile_parts_dir" || return 1
	if [[ $JSON_MODE -eq 1 ]]; then
		cli_result=(legacy)
	else
		printf 'Directories found for this system:\n\n'
		if [[ ${#directories[@]} -eq 0 ]]; then printf 'No directories selected.\n'; fi
	fi
	for dir in "${directories[@]}"; do
		if [[ $JSON_MODE -eq 1 ]]; then
			available=0
			[[ ! -d "$dir" ]] || available=1
			cli_result+=("" "$dir" "$available")
		elif [[ -d "$dir" ]]; then
			printf '\t%s\n' "$dir"
		else
			printf '\t(cannot process directory %s as it does not exist)\n' "$dir"
		fi
	done
}

#stows links from common and parts
function execstow(){
	local stowcmd=${1:-} #stow, delete or restow
	local dry_run_info_string="(but we are in dry-run mode)"
	local dirs_to_process_file=""
	local dir
	local package_name
	local packages
	local stow_args
	local create_dirs
	local stow_verbosity
	local stow_verb
	local stow_version
	local stow_exec
	local dirtostow
	local cwd
	local stow_command_display
	local skip_stow_execution=0
	local processed_dir_count=0
	local processed_package_count=0
	local processed_file_count=0
	local changed_file_count=0
	local package_file_count
	local summary_verb
	local summary_dir_word
	local changed_note
	local before_link_states_file=""
	local after_link_states_file=""
	local stow_status
	local conflict_count=0
	local conflict_part_count=0
	local failed_part_count=0
	local problem_part_count=0
	local applied_part_count=0
	local problems
	local changed_after

	if [ -z "$stowcmd" ]; then
		echo "You need to specify the stow command: e.g. stow, delete or restow" >&2
		exit 1
	fi

	if [[ "$stowcmd" != "stow" && "$stowcmd" != "restow" && "$stowcmd" != "delete" ]]; then
		echo "Unsupported stow command: $stowcmd" >&2
		exit 1
	fi

	require_dotfile_dir
	find_matching_directories "$dotfile_parts_dir" || return 1

	# Step 2: Loop through the array of directories
    debugEcho "Directories to process:"
    create_temp_file dirs_to_process_file

	for dir in "${directories[@]}"; do
	    if [ -d "$dir" ]; then
	        echo -e "\t${dir}" >> "${dirs_to_process_file}"
	        debugEcho -e "\t${dir}"
	    else
	        echo -e "\t(cannot process directory $dir as it does not exist)"
	    fi
	done

	if verbose_enabled; then
		echo -e '\nDotfiles to process:\n'
		awk 'BEGIN { FS="/" } { print $(NF-1),$NF }' "${dirs_to_process_file}" | awk '{ if (!seen[$1]++) order[++n]=$1; items[$1]=(items[$1]?items[$1]", ":"")$2 } END{ for(i=1;i<=n;i++) print order[i]": "items[order[i]] }'
		echo ""
	fi
	release_temp_file "$dirs_to_process_file"
	dirs_to_process_file=""
	# restow only ever adjusts already-backed-up conflicts and re-links
	# existing packages, so confirming it interactively on every run is
	# just noise -- unlike stow/delete, which need explicit consent since
	# they create or remove links for the first time.
	if [[ "$stowcmd" != "restow" ]]; then
		confirm_continue
		echo ""
	fi
	for dir in "${directories[@]}"; do
	    cd "$dir"
		if ! list_part_packages; then
			echo "Stopped before Stow in ${dir}: its packages could not be listed." >&2
			exit 1
		fi
		packages=("${part_packages[@]+"${part_packages[@]}"}")

			if [[ ${#packages[@]} -eq 0 ]]; then
			echo "Nothing to stow found here at $dir"
			continue
		fi

		processed_dir_count=$((processed_dir_count + 1))
		processed_package_count=$((processed_package_count + ${#packages[@]}))
		for package_name in "${packages[@]}"; do
			package_file_count=0
			while IFS= read -r -d ''; do
				package_file_count=$((package_file_count + 1))
			done < <(find "./$package_name" -mindepth 1 ! -type d -print0)
			processed_file_count=$((processed_file_count + package_file_count))
		done

		if [[ $stowcmd == "stow" || $stowcmd == "restow" ]]; then
			# Every part is checked right before it changes anything, with
			# the options its own Stow call reads, so one run reports the
			# conflicts of all parts. From the first part with a problem
			# on, parts are only checked: nothing more is changed.
			if ! check_part_conflicts "$stowcmd" "${packages[@]}"; then
				echo "Stopped before Stow in ${dir}: a target path could not be inspected or prepared." >&2
				exit 1
			fi
			if [[ $PART_CONFLICTS_FOUND -gt 0 ]]; then
				conflict_count=$((conflict_count + PART_CONFLICTS_FOUND))
				conflict_part_count=$((conflict_part_count + 1))
				problem_part_count=$((problem_part_count + 1))
				continue
			fi
			[[ $problem_part_count -eq 0 ]] || continue
			create_dirs=0
			if [[ $stowcmd == "stow" ]]; then
				create_dirs=1
			fi
			if ! prepare_stow_targets "$(pwd -P)" "$create_dirs" "${packages[@]}"; then
				echo "Stopped before Stow in ${dir}: a target path could not be inspected or prepared." >&2
				exit 1
			fi
			if [[ $DRY_RUN -eq 1 && $((BACKUP_CONFLICTS_FOUND + FOLDED_LINKS_FOUND)) -gt 0 ]]; then
				skip_stow_execution=1
			else
				skip_stow_execution=0
			fi
		else
			[[ $problem_part_count -eq 0 ]] || continue
			skip_stow_execution=0
		fi

		stow_verbosity=0
		if [[ $DEBUG_MODE -eq 1 ]]; then
			stow_verbosity=1
		fi

		stow_verb="Stowing"
		if [[ $DRY_RUN -eq 1 ]]; then
			stow_verb="Simulating stow ${dry_run_info_string}"
		fi
		
		stow_version="${STOW_VERSION:-2.4.1}"
		stow_exec="/opt/stow-$stow_version/bin/stow"
		if [[ ! -x "$stow_exec" ]]; then
			echo "Stow executable not found or not executable: $stow_exec" >&2
			exit 1
		fi

		dirtostow="$(basename "$dir")"
		cwd=$(pwd)
		# --no-folding: every part is its own Stow directory, and a directory
		# folded into one part blocks all others that need it because of
		# cross-package ownership. Real directories with per-file links
		# can be shared.
		stow_args=( "--verbose=$stow_verbosity" "--no-folding" "--target=$HOME" )
		stow_command_display="${stow_exec} --verbose=${stow_verbosity} --no-folding --target=\"$HOME\""
		if [[ $DRY_RUN -eq 1 && $skip_stow_execution -eq 0 ]]; then
			stow_args+=( "--simulate" )
			stow_command_display="${stow_command_display} --simulate"
		fi
		stow_args+=( "--$stowcmd" )
		stow_command_display="${stow_command_display} --${stowcmd}"
		for package_name in "${packages[@]}"; do
			stow_args+=( "$package_name" )
			stow_command_display="${stow_command_display} ${package_name}"
		done

		if verbose_enabled; then
			echo "${stow_verb} ${bold}${dirtostow}${boldend} in ${bold}${cwd}${boldend} with command ${bold}${stow_command_display}${boldend}"
		fi
		if [[ $DRY_RUN -eq 1 && $skip_stow_execution -eq 1 ]]; then
			echo "Skipping Stow simulation because dry-run keeps conflicting files and folded directory symlinks in place; a real run resolves them first. The conflict check already covered this part."
		else
			# Real-change reporting: diff link state before and
			# after Stow. Debug text uses Stow's trace. JSON still needs the counts.
			if [[ $DRY_RUN -eq 0 && ( $DEBUG_MODE -eq 0 || $JSON_MODE -eq 1 ) ]]; then
				before_link_states_file=""
				after_link_states_file=""
				create_temp_file before_link_states_file
				snapshot_link_states "$before_link_states_file" "${packages[@]}"
			fi
			stow_status=0
			"$stow_exec" "${stow_args[@]}" || stow_status=$?
			if [[ $DRY_RUN -eq 0 && ( $DEBUG_MODE -eq 0 || $JSON_MODE -eq 1 ) ]]; then
				create_temp_file after_link_states_file
				snapshot_link_states "$after_link_states_file" "${packages[@]}"
				report_link_changes "$before_link_states_file" "$after_link_states_file" "$stowcmd"
				release_temp_file "$before_link_states_file"
				release_temp_file "$after_link_states_file"
				before_link_states_file=""
				after_link_states_file=""
			fi
			if [[ $stow_status -ne 0 ]]; then
				if [[ $DRY_RUN -eq 1 ]]; then
					echo "Stow's simulation failed in ${dir} (exit ${stow_status})." >&2
				elif [[ "$stowcmd" == "delete" ]]; then
					echo "Stow failed in ${dir} (exit ${stow_status})." >&2
				else
					echo "Stow failed in ${dir} (exit ${stow_status}) after its conflict check passed; that part may be partly changed: its backups, unfolds and some links can already be in place." >&2
				fi
				if [[ "$stowcmd" == "delete" ]]; then
					exit "$stow_status"
				fi
				failed_part_count=$((failed_part_count + 1))
				problem_part_count=$((problem_part_count + 1))
				continue
			fi
		fi
		applied_part_count=$((applied_part_count + 1))
	done

	# Conflicts found by a check changed nothing in their part; a failed
	# real Stow call may have changed its part.
	if [[ $problem_part_count -gt 0 ]]; then
		problems=""
		if [[ $conflict_part_count -gt 0 ]]; then
			problems="${conflict_count} conflict(s) in ${conflict_part_count} part(s)"
		fi
		if [[ $failed_part_count -gt 0 ]]; then
			[[ -z "$problems" ]] || problems="${problems} and "
			if [[ $DRY_RUN -eq 1 ]]; then
				problems="${problems}a failed Stow simulation in ${failed_part_count} part(s)"
			else
				problems="${problems}a failed Stow call in ${failed_part_count} part(s), which may be partly changed"
			fi
		fi
		if [[ $DRY_RUN -eq 1 ]]; then
			changed_after="nothing was changed"
		else
			changed_after="${applied_part_count} part(s) were completed before the first problem, and the parts after it were only checked"
		fi
		echo "execstow stopped: ${problems}, listed above; ${changed_after}. Resolve all of them, then run execstow ${stowcmd} again." >&2
		exit 1
	fi

	summary_verb="Processed"
	if [[ $DRY_RUN -eq 1 ]]; then
		summary_verb="Would process"
	fi
	summary_dir_word="directory"
	[[ $processed_dir_count -eq 1 ]] || summary_dir_word="directories"
	changed_note=""
	if [[ $DRY_RUN -eq 0 && $changed_file_count -gt 0 ]]; then
		changed_note=" (${changed_file_count} changed)"
	fi
	if [[ $JSON_MODE -eq 1 ]]; then
		cli_result=("$stowcmd" "$processed_dir_count" "$processed_package_count" "$processed_file_count" "$changed_file_count")
	else
		echo "${summary_verb} ${processed_file_count} file(s) in ${processed_package_count} package(s) across ${processed_dir_count} ${summary_dir_word}${changed_note}."
		if [[ $DRY_RUN -eq 0 && $DEBUG_MODE -eq 0 && $changed_file_count -eq 0 ]]; then
			printf 'No managed links changed.\n'
		fi
	fi

	run_post_stow_hooks "$stowcmd"
}

# Runs the dotfiles tree's own post-stow hooks, if it has any.
#
# envmaker is a generic Stow wrapper and stays policy-neutral: it knows only
# that a dotfiles tree may ship executables under hooks/post-stow.d/, and runs
# them after a real stow/restow has changed links. What they check is the
# dotfiles repo's business -- for example, a dependency check hook that
# runs after the links have been applied.
#
# Contract:
#   - Location: $dotfile_dir/hooks/post-stow.d/*, executable files only.
#   - Ordering: lexical, so a NN- prefix can sequence them.
#   - Argument: the stow command that just ran (stow|restow).
#   - Environment: DOTFILES_DIR is exported for the hook's convenience.
#   - Timing: after the links are in place, never in dry-run -- a hook is meant
#     to observe the state stow just produced, and in dry-run there is none.
#   - Exit status: reported as a warning and otherwise ignored. Stow has
#     already run; failing the wrapper afterwards would report a link operation
#     as failed when it in fact succeeded, and rolling back a completed restow
#     is worse than warning about it.
function run_post_stow_hooks(){
	local stowcmd=$1
	local hooks_dir="${dotfile_dir}/hooks/post-stow.d"
	local hook hook_status

	[[ "$stowcmd" == "stow" || "$stowcmd" == "restow" ]] || return 0
	[[ $DRY_RUN -eq 0 ]] || return 0
	[[ -d "$hooks_dir" ]] || return 0

	for hook in "$hooks_dir"/*; do
		[[ -f "$hook" && -x "$hook" ]] || continue
		hook_status=0
		DOTFILES_DIR="$dotfile_dir" dft_run_external "$hook" "$stowcmd" || hook_status=$?
		if [[ $hook_status -ne 0 ]]; then
			echo "Warning: post-stow hook ${hook##*/} reported a problem (exit ${hook_status})." >&2
		fi
	done

	return 0
}

#lists stowed links in $HOME
function ls(){
	scan_stowed_links
	if [[ $JSON_MODE -eq 0 ]]; then printf 'Symlinks to dotfiles:\n\n'; fi
	print_stowed_link_paths "$stowed_link_records"
	if [[ $JSON_MODE -eq 0 && $stowed_link_count -eq 0 ]]; then
		printf 'No links managed by %s were found.\n' "$dotfile_dir"
	fi
}

# Extract the function name from the first argument
function_name=$1

# Remove the first argument and keep the rest
shift

# Public dispatch only: internal helpers cannot bypass the shared mutation guard.
case "$function_name" in
    execstow|del)
        dft_guard_legacy_entry "$DRY_RUN" "${script_dir}/envmaker.sh" "${ORIGINAL_ARGS[@]}"
        if [[ $JSON_MODE -eq 1 ]]; then announce_modes >&2; else announce_modes; fi
        run_shell_output "$function_name" "$function_name" "$@"
        if [[ "$function_name" == execstow ]]; then
            register_applied_checkout "$1"
        fi
        ;;
    listdirs|ls) run_shell_output "$function_name" "$function_name" "$@" ;;
    *)
        echo "Error: Function '$function_name' not found" >&2
        usage >&2
        exit 1
        ;;
esac
