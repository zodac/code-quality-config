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
    local kind="${1}" file name clash
    local -A modules=()
    for file in "${SHARED_DIR}/scripts/${kind}"/*.sh "${OVERRIDES}/${kind}"/*.sh; do
        [[ ! -f "${file}" ]] || modules["${file##*/}"]="${file}"
    done
    local -a names=()
    mapfile -t names < <(printf '%s\n' "${!modules[@]}" | LC_ALL=C sort || true)
    for name in "${names[@]}"; do
        # Every module's functions are in one place, where a second one with the same name would silently replace the first
        clash="$(sed -nE 's/^([a-zA-Z_][a-zA-Z0-9_]*)\(\) *[{(].*/\1/p' "${modules[${name}]}" | while IFS= read -r function; do
            ! declare -F "${function}" > /dev/null || echo "${function}"
        done || true)"
        [[ -z "${clash}" ]] || die "${modules[${name}]} has a function whose name is taken: ${clash//$'\n'/, }"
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
PROTECTED=() # git pathspecs of files that find_files leaves out: a setting of the updater
leave_out_protected() {
    local file protected
    local -a found=("${FILES[@]}")
    protected="$(git -c core.quotePath=false ls-files --cached --others --exclude-standard --deduplicate -- "${PROTECTED[@]}")" \
        || die "git could not list the protected files: ${PROTECTED[*]}"
    FILES=()
    for file in "${found[@]}"; do
        grep -qxF -- "${file}" <<< "${protected}" || FILES+=("${file}")
    done
}

find_files() {
    local list file
    FILES=()
    list="$(git -c core.quotePath=false ls-files --cached --others --exclude-standard --deduplicate -- "${@}")" \
        || die "git could not list the files that match: ${*}"
    while IFS= read -r file; do
        [[ ! -f "${file}" ]] || FILES+=("${file}")
    done <<< "${list}"
    [[ "${#PROTECTED[@]}" -eq 0 || "${#FILES[@]}" -eq 0 ]] || leave_out_protected
}

# shellcheck disable=SC2034,SC2312  # used by the scripts that source this file; id does not fail
HOST_USER="$(id -u):$(id -g)"

# A directory that is kept between runs, for what a tool downloads or builds. Shared by every project.
cache_dir() {
    local dir="${GATE_CACHE_DIR:-${XDG_CACHE_HOME:-${HOME}/.cache}/code-quality-gate}/${1}"
    mkdir -p "${dir}"
    echo "${dir}"
}

# The image of a language, in the version that the project's own Dockerfiles use, or else the shared one: its name in
# scripts/lib/images.sh, then the suffix to use instead of the Dockerfile's (optional)
project_image() {
    local version="" pattern="^FROM\\s+(--platform=\\S+\\s+)?${1}:\\K[0-9][^\\s@]*"
    find_files '*Dockerfile'
    if [[ "${#FILES[@]}" -gt 0 ]]; then
        version="$(grep -hoP "${pattern}" "${FILES[@]}" | sort -V | tail -n 1 || true)"
    fi
    if [[ -z "${version}" ]]; then
        # shellcheck disable=SC2154  # in lib/images.sh
        echo "${IMAGES[${1}]}"
    elif [[ -n "${2:-}" ]]; then
        echo "${1}:${version%%-*}${2}"
    else
        echo "${1}:${version}"
    fi
}
