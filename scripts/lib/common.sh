# shellcheck shell=bash
# ------------------------------------------------------------------------------
# What gate.sh and update.sh share: where they are, the project's overrides, and loading the modules.
# ------------------------------------------------------------------------------

warn() { echo "⚠️  ${*}" >&2; }

die() {
    echo "❌ ${*}" >&2
    exit 1
}

# The git commands and file names below all count from the root of the project, wherever the script was called from
SHARED_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
REPO_ROOT="$(git rev-parse --show-toplevel)" || die "Not inside a git repository"
cd "${REPO_ROOT}" || exit 1

# This repository as seen from the project: `code-quality-config`, or `.` when it checks itself
SHARED="$(realpath --relative-to="${REPO_ROOT}" "${SHARED_DIR}")"
[[ "${SHARED}" != ..* ]] || die "${SHARED_DIR} is outside the project ${REPO_ROOT}: run it from the project"

OVERRIDES="code-quality-config-overrides"

# Sources the modules in scripts/<kind>, and the project's in code-quality-config-overrides/<kind>, in the order of their file
# names. A project's module replaces the shared one with the same file name.
load_modules() {
    local kind="${1}" file name
    local -A modules=()
    for file in "${SHARED_DIR}/scripts/${kind}"/*.sh "${OVERRIDES}/${kind}"/*.sh; do
        [[ ! -f "${file}" ]] || modules["${file##*/}"]="${file}"
    done
    local -a names=()
    mapfile -t names < <(printf '%s\n' "${!modules[@]}" | LC_ALL=C sort || true)
    for name in "${names[@]}"; do
        # shellcheck source=/dev/null  # each module is linted as a file of its own
        source "${modules[${name}]}"
    done
}

# Sources the project's settings, if it has any
load_settings() {
    local file="${OVERRIDES}/${1}"
    # shellcheck source=/dev/null  # the project's own
    [[ ! -f "${file}" ]] || source "${file}"
}

# Sets FILES to the project's files that match any of the git pathspecs. New files that aren't in git yet count too, unless
# ignored. Submodules' files never do, nor files that are deleted but not committed.
# A failure stops the script: an empty list would pass for "nothing to check".
find_files() {
    local list file
    FILES=()
    list="$(git -c core.quotePath=false ls-files --cached --others --exclude-standard --deduplicate -- "${@}")" \
        || die "git could not list the files that match: ${*}"
    while IFS= read -r file; do
        [[ ! -f "${file}" ]] || FILES+=("${file}")
    done <<< "${list}"
}
