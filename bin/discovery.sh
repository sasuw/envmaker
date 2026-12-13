# shellcheck shell=bash
# Shared source-local selection; sourced by envmaker.sh.

#rules check (from rules dir, each script should return 0 or 1)
check_and_execute_rule() {
    local file_path="$1"
    local rule_name
    local rule_exit
    debugEcho "Starting check_and_execute_rule with file path ${file_path}"

    # Check if the file exists
    if [[ -f "$file_path" ]]; then
        [[ -x "$file_path" ]] || return 1
        rule_name=$(basename "${file_path}")
        debugEcho "We found a rule with name $rule_name, let's execute the rule script."

        # Execute the script
        if dft_run_external "$file_path" >/dev/null; then
            debugEcho "Rule script executed successfully with return value 0."
            if verbose_enabled; then
                echo "Rule $rule_name active"
            fi
            return 0 # Return true (0) on success
        else
            rule_exit=$?
            debugEcho "Rule script execution failed with exit code $rule_exit."
            debugEcho "Rule $rule_name not active"
            return 1 # Return false (1) on failure
        fi
    else
        debugEcho "We did not find a rule script with file path ${file_path}"
        return 2 # Return false (1) if the file doesn't exist
    fi
}

# A selector value names one directory below its group. Reject anything that
# could name a path outside it or act as a find pattern: an empty value, `.`,
# `..`, a `/`, a newline, or a glob character.
discovery_selector_value_is_safe() {
    local value="$1"
    [[ -n "$value" ]] || return 1
    case "$value" in
        . | .. | */* | *$'\n'* | *[][*?\\]*) return 1 ;;
    esac
    return 0
}

# An alternative directory name lists values separated by `_OR_` or by a bare
# uppercase `OR`; `_OR_` is consumed as a whole, so `bsd_OR_macos` lists `bsd`
# and `macos`, and `aORlaptopORb` lists `a`, `laptop` and `b`. The name matches
# when one listed value equals VALUE exactly. A name without a separator, or
# one equal to VALUE, is not an alternative: the direct match covers it.
discovery_alternative_name_matches() {
    local name="$1" value="$2" listed
    [[ "$name" == *OR* && "$name" != "$value" ]] || return 1
    # `/` cannot occur in a directory name, so it marks the component borders.
    listed=${name//_OR_//}
    listed=${listed//OR//}
    [[ "/${listed}/" == *"/${value}/"* ]]
}

# Fallback for a part without a regular rules/<part> file.
# Only three built-in two-level groups are evaluated:
#   hostname     value of the `hostname` command selects parts/hostname/<value>
#   ostype       value of the built-in `ostype` function selects parts/ostype/<value>
#   application  `command -v <child>` (presence only) selects parts/application/<child>
# An alternative directory lists several values in its name, separated by
# `_OR_` or a bare uppercase `OR` (see discovery_alternative_name_matches).
# Every alternative directory that lists the value is selected, in byte order,
# before the value's own directory. Any other ruleless part is inactive: its
# name is never executed and its children are never scanned. An empty, failed
# or unsafe selector value selects nothing. A failed listing of the
# alternatives fails discovery instead of returning a partial selection.
#
# Names are compared byte for byte. Bash's case options, set by a caller or
# inherited through BASHOPTS, would make `case`, `[[ == ]]` and
# ${name//pattern/} ignore case (nocasematch) or globs ignore it (nocaseglob),
# so they are off while a group is selected and restored afterwards.
select_ruleless_group() {
    local restore_nocasematch=0 restore_nocaseglob=0 rc=0
    if shopt -q nocasematch; then restore_nocasematch=1; shopt -u nocasematch; fi
    if shopt -q nocaseglob; then restore_nocaseglob=1; shopt -u nocaseglob; fi
    discovery_select_group "$@" || rc=$?
    if [[ $restore_nocasematch -eq 1 ]]; then shopt -s nocasematch; fi
    if [[ $restore_nocaseglob -eq 1 ]]; then shopt -s nocaseglob; fi
    return "$rc"
}

discovery_select_group() {
    local base_dir="$1"
    local group="$2"
    local group_dir="${base_dir}/${group}"
    local value=""
    local dir_to_add
    local subdir
    local subdir_name
    local record
    local listed_complete=0
    local candidates=()

    case "$group" in
        hostname | ostype)
            if command -v "$group" >/dev/null 2>&1; then
                value=$(dft_run_external "$group" 2>/dev/null) || value=""
            fi
            if ! discovery_selector_value_is_safe "$value"; then
                debugEcho "Selector ${group} returned no usable value; selecting nothing below ${group_dir}"
                return 0
            fi
            # NUL-delimited and byte-sorted, so every name and every locale
            # gives the same stable order. The reader cannot see the status of
            # a process substitution, so the producer appends an empty record
            # only after both find and sort succeeded; find never prints an
            # empty path. Without it the listing is incomplete.
            while IFS= read -r -d '' record; do
                if [[ -z "$record" ]]; then
                    listed_complete=1
                    break
                fi
                candidates+=("$record")
            done < <(
                set -o pipefail
                find "$group_dir/" -mindepth 1 -maxdepth 1 -type d -name '*OR*' -print0 |
                    LC_ALL=C sort -z && printf '\0'
            )
            if [[ $listed_complete -ne 1 ]]; then
                printf 'Cannot list the alternative directories in %s; discovery stopped.\n' "$group_dir" >&2
                return 1
            fi
            for dir_to_add in "${candidates[@]+"${candidates[@]}"}"; do
                subdir_name=${dir_to_add##*/}
                debugEcho "Checking OR-dir ${dir_to_add}"
                if discovery_alternative_name_matches "$subdir_name" "$value"; then
                    debugEcho "Adding ${dir_to_add}"
                    directories+=("${group_dir}/${subdir_name}")
                fi
            done
            dir_to_add="${group_dir}/${value}"
            debugEcho "Checking dir ${dir_to_add}"
            if [[ -d "$dir_to_add" ]]; then
                debugEcho "Adding ${dir_to_add}"
                directories+=("$dir_to_add")
            fi
            ;;
        application)
            # Presence check only: neither `application` nor a child is executed.
            for subdir in "$group_dir"/*/; do
                [[ -d "$subdir" ]] || continue
                subdir_name=$(basename "$subdir")
                if command -v "$subdir_name" >/dev/null 2>&1; then
                    debugEcho "Subdirectory ${subdir_name} found"
                    directories+=("${group_dir}/${subdir_name}")
                else
                    debugEcho "Subdirectory ${subdir_name} not found"
                fi
            done
            ;;
        *)
            debugEcho "Directory ${group} has no rule and is not a built-in selector group; inactive"
            if verbose_enabled; then
                echo "Part $group has no rule; inactive"
            fi
            ;;
    esac
}

find_matching_directories() {
    # The base directory you want to search in
    local base_dir="$1"
    local dir
    local dir_name
    local result
    local dir_to_add

    directories=()

    if [[ ! -d "$base_dir" ]]; then
        echo "Dotfile parts directory not found: $base_dir" >&2
        return 1
    fi

    # Loop through each subdirectory in the base directory
    for dir in "$base_dir"/*/; do
        [[ -d "$dir" ]] || continue
        dir_name=$(basename "$dir")

        set +e
        check_and_execute_rule "${rules_dir}/${dir_name}"
        result=$?
        set -e
        local dir_to_add="${base_dir}/${dir_name}"
        if [[ $result -eq 0 ]]; then
            debugEcho "Adding directory based on RULE: ${dir_name}"
            directories+=("$dir_to_add")
        elif [[ $result -eq 1 ]]; then
            debugEcho "Not adding directory based on RULE: ${dir_name}, also not checking further"
        else
            debugEcho "Directory ${dir_name} is not rule-based."
            select_ruleless_group "$base_dir" "$dir_name" || return 1
        fi
        debugEcho -e "--------------------------\n"
    done

    if [ -d "$dotfile_dir/common" ]; then
        directories+=("$dotfile_dir/common")
    fi
}

# Root-local interface. Bash dynamic scope keeps legacy discovery intact while
# each stack source receives its own rule context. Rules retain the caller cwd.
discover_source() {
    local dotfile_dir="$1"
    local dotfile_parts_dir="$1/parts"
    local rules_dir="$1/rules"
    local DOTFILES_DIR="$1"
    local ENVMAKER_SOURCE_ID="$2"
    export DOTFILES_DIR ENVMAKER_SOURCE_ID
    find_matching_directories "$dotfile_parts_dir"
}

# Freeze discovery once, preserving source order and separate Stow/package
# identities. These arrays are the input boundary for the later winner planner.
discover_stack_packages() {
    local i dir package_dir
    STACK_DIRECTORY_SOURCES=()
    STACK_DIRECTORY_PATHS=()
    STACK_PACKAGE_SOURCES=()
    STACK_PACKAGE_PATHS=()
    for ((i = 0; i < ${#DFT_SOURCE_IDS[@]}; i++)); do
        discover_source "${DFT_SOURCE_ROOTS[i]}" "${DFT_SOURCE_IDS[i]}" || return 1
        for dir in "${directories[@]+"${directories[@]}"}"; do
            STACK_DIRECTORY_SOURCES+=("${DFT_SOURCE_IDS[i]}")
            STACK_DIRECTORY_PATHS+=("$dir")
            for package_dir in "$dir"/*/; do
                [[ -d "$package_dir" ]] || continue
                STACK_PACKAGE_SOURCES+=("${DFT_SOURCE_IDS[i]}")
                STACK_PACKAGE_PATHS+=("${package_dir%/}")
            done
        done
    done
}

# Raw candidate inventory for a frozen selected package. NUL termination keeps
# spaces, delimiters and embedded newlines intact. find's default physical walk
# reports source symlinks as entries without descending into their targets.
# Ignore filtering, type validation and precedence belong to the next phase.
enumerate_source_entries() {
    find "$1" -mindepth 1 -print0
}

list_stack_directories() {
    local i
    discover_stack_packages || return 1
    if [[ $JSON_MODE -eq 1 ]]; then
        cli_result=(stack)
    else
        printf 'Directories found for this system (source-qualified):\n\n'
        if [[ ${#STACK_DIRECTORY_PATHS[@]} -eq 0 ]]; then printf 'No directories selected.\n'; fi
    fi
    i=0
    while [[ ${STACK_DIRECTORY_PATHS[i]+present} ]]; do
        if [[ $JSON_MODE -eq 1 ]]; then
            cli_result+=("${STACK_DIRECTORY_SOURCES[i]}" "${STACK_DIRECTORY_PATHS[i]}" 1)
        else
            printf '    %s:%s\n' "${STACK_DIRECTORY_SOURCES[i]}" "${STACK_DIRECTORY_PATHS[i]}"
        fi
        i=$((i + 1))
    done
}
