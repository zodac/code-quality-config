#!/bin/bash
# ------------------------------------------------------------------------------
# Script Name:  update.sh
#
# Description:  Moves every pinned version in the project to the newest one. What it can update ("updates") are the modules in
#               scripts/update.d, plus the project's own in code-quality-config-overrides/update.d. They run one at a time, in
#               the order of their file names, as one may need what an earlier one changed.
#
#               The submodules come first. If that brings a new version of this script, it starts again as that version.
#
#               An update that fails is reported, and the others still run: one registry that is down doesn't stop the rest.
#               Pre-releases are never used. A new MAJOR version of a Docker image is reported instead of applied.
#
#               This only edits files. An update never builds the project, and never takes a version back because something fails with it:
#               that is for the gate and the CI to find out, so that a failing job tells the user. Run the gate afterwards.
#
#               scripts/README.md explains how a project configures, extends or replaces the updates.
#
# Usage:        code-quality-config/scripts/update.sh [option...] [update...]        (default: every update that applies)
#
#               -l, --list      Show which updates would run, and why the others wouldn't, then stop
#               -h, --help      Show this text
#
# Environment:  GITHUB_TOKEN         (optional) raises the GitHub API's rate limit
#               UPDATE_SUMMARY_FILE  (optional) each change made is appended here, one per line
#               UPDATE_NOTES_FILE    (optional) each new version that was found but not applied is appended here
#
# Requirements: bash 5.1+, curl, docker, git, jq, GNU coreutils, grep and sed
#
# Exit codes:   0 - done, including updates that failed and were reported
#               1 - a check of the result failed (see add_check), a protected file changed, or the arguments or settings are wrong
# ------------------------------------------------------------------------------

# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# shellcheck disable=SC2310
set -euo pipefail
shopt -s inherit_errexit

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/images.sh
source "${SHARED_DIR}/scripts/lib/images.sh"
# shellcheck source=lib/registry.sh
source "${SHARED_DIR}/scripts/lib/registry.sh"

# ── For the modules ───────────────────────────────────────────────────────────

UPDATES=()
CHECKS=()
declare -A UPDATE_TITLES=() UPDATE_PATHS=()

# Adds an update: its name, what it does, and the git pathspecs of the files it is for. It runs the function update_<name>, with
# those files as its arguments (`-` in the name becomes `_`). Without pathspecs it always runs, with no arguments.
add_update() {
    local name="${1}" title="${2}"
    shift 2
    [[ "${name}" =~ ^[a-z0-9-]+$ ]] || die "'${name}' is not a valid name for an update"
    [[ ! -v "UPDATE_TITLES[${name}]" ]] || die "Two modules add the update '${name}'"
    UPDATES+=("${name}")
    UPDATE_TITLES["${name}"]="${title}"
    UPDATE_PATHS["${name}"]="$(printf '%s\n' "${@}")"
}

# Adds a function to call when everything is updated. If it fails, so does the whole run: for versions that must stay the same as
# each other, for example.
add_check() { CHECKS+=("${1}"); }

# Reports a version, and records it if it changed: name, old, new
report() {
    if [[ "${2}" == "${3}" ]]; then
        echo "  ${1}: ${3} (up to date)"
    else
        echo "  ${1}: ${2} → ${3}"
        echo "${1}: ${2} → ${3}" >> "${UPDATE_SUMMARY_FILE}"
    fi
}

# Records a new version that was found but not applied
note() {
    echo "  ℹ️  ${*}"
    # Once is enough, though several files may lead to it
    grep -qxF -- "${*}" "${UPDATE_NOTES_FILE}" 2>/dev/null || echo "${*}" >> "${UPDATE_NOTES_FILE}"
}

# Replaces a text with another in files, both taken literally. Not where it goes on as a longer version (1.2 in 1.2.3).
replace_text() {
    local old="${1}" new="${2}"
    shift 2
    OLD="${old}" NEW="${new}" perl -pi -e 's/(?<![\w.\/-])\Q$ENV{OLD}\E(?![\w@-]|\.\w)/$ENV{NEW}/g' -- "${@}"
}

# ── The project's settings ────────────────────────────────────────────────────

declare -A SKIP=() # updates not to run: SKIP[name]="why"
declare -A HOLD=() # versions to leave alone, by the name of the image or action, or the path of the submodule: HOLD[postgres]="why"
PROTECTED=()       # git pathspecs of files that no update may touch
ACTIONS_APPLY=true # false: only report new versions of GitHub Actions
# shellcheck disable=SC2034  # used by update.d/60-npm.sh
NPM_PINS=false     # whether npm packages pinned to one version (1.2.3) move as well, within their major
# shellcheck disable=SC2034  # used by update.d/20-images.sh
IMAGE_FILES=()     # git pathspecs of files, besides the Dockerfiles, that hold images: "image:version" in quotes, or `image: image:version`

check_settings() {
    local name list
    for name in "${!SKIP[@]}"; do
        [[ -v "UPDATE_TITLES[${name}]" ]] || die "${OVERRIDES}/update.conf skips '${name}', which is not an update (they are: ${UPDATES[*]})"
        [[ -n "${SKIP[${name}]}" ]] || die "${OVERRIDES}/update.conf skips '${name}' without a reason: SKIP[${name}]=\"<why>\""
    done
    for name in "${!HOLD[@]}"; do
        [[ -n "${HOLD[${name}]}" ]] || die "${OVERRIDES}/update.conf holds '${name}' without a reason: HOLD[${name}]=\"<why>\""
    done
    for name in "${PROTECTED[@]}"; do
        list="$(git ls-files -- "${name}")"
        [[ -n "${list}" ]] || die "${OVERRIDES}/update.conf protects '${name}', but no file matches it"
    done
    [[ "${ACTIONS_APPLY}" == true || "${ACTIONS_APPLY}" == false ]] || die "ACTIONS_APPLY must be true or false"
}

# The names and contents of the protected files, whether git knows of a change or not
fingerprint_protected() {
    git -c core.quotePath=false ls-files -z --cached --others --exclude-standard --deduplicate -- "${PROTECTED[@]}" \
        | sort -z | xargs -0 sha256sum 2>&1 | sha256sum || true
}

# ── Entry point ───────────────────────────────────────────────────────────────

usage() {
    sed -n '/^# Description:/,/^# Exit codes:/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

# Sets FILES, and SKIPPED to why the update won't run, or to nothing if it will
consider() {
    local name="${1}"
    local -a paths=()
    FILES=()
    SKIPPED=""
    if [[ "${#CHOSEN[@]}" -gt 0 && ! -v "CHOSEN[${name}]" ]]; then
        SKIPPED="not chosen"
    elif [[ "${#CHOSEN[@]}" -eq 0 && -v "SKIP[${name}]" ]]; then
        SKIPPED="skipped by update.conf: ${SKIP[${name}]}"
    elif [[ -n "${UPDATE_PATHS[${name}]}" ]]; then
        mapfile -t paths <<< "${UPDATE_PATHS[${name}]}"
        find_files "${paths[@]}"
        [[ "${#FILES[@]}" -gt 0 ]] || SKIPPED="no files for it"
    fi
}

shared_commit() { git -C "${SHARED_DIR}" rev-parse HEAD; }

main() {
    local argument name status before after check failed_checks=0
    local -a names=() failed=()
    local list=false
    for argument in "${@}"; do
        case "${argument}" in
            -l | --list) list=true ;;
            -h | --help)
                usage
                exit 0
                ;;
            -*) die "Unknown option '${argument}' (see --help)" ;;
            *) names+=("${argument}") ;;
        esac
    done

    load_modules update.d
    load_settings update.conf
    check_settings
    for name in "${names[@]}"; do
        [[ -v "UPDATE_TITLES[${name}]" ]] || die "Unknown update '${name}' (they are: ${UPDATES[*]})"
        CHOSEN["${name}"]=true
    done

    if [[ "${list}" == true ]]; then
        for name in "${UPDATES[@]}"; do
            consider "${name}"
            if [[ -n "${SKIPPED}" ]]; then echo "⏭️  ${name}: ${SKIPPED}"; else echo "▶  ${name}: ${UPDATE_TITLES[${name}]}"; fi
        done
        exit 0
    fi

    # The modules run in subshells, so what they find has to be in files
    TEMP_DIR="$(mktemp -d)"
    trap 'rm -rf "${TEMP_DIR}"' EXIT
    export UPDATE_SUMMARY_FILE="${UPDATE_SUMMARY_FILE:-${TEMP_DIR}/summary}"
    export UPDATE_NOTES_FILE="${UPDATE_NOTES_FILE:-${TEMP_DIR}/notes}"
    touch "${UPDATE_SUMMARY_FILE}" "${UPDATE_NOTES_FILE}"

    if [[ "${#PROTECTED[@]}" -gt 0 ]]; then
        # Kept when this script starts again, as an update has run by then
        export UPDATE_PROTECTED_BEFORE="${UPDATE_PROTECTED_BEFORE:-$(fingerprint_protected)}"
    fi
    before="$(shared_commit)"
    for name in "${UPDATES[@]}"; do
        # It ran before this version of the script was started
        [[ "${name}" != submodules || -z "${UPDATE_RESTARTED:-}" ]] || continue
        consider "${name}"
        if [[ -n "${SKIPPED}" ]]; then
            [[ "${SKIPPED}" != skipped* ]] || echo "⏭️  ${name}: ${SKIPPED}"
            continue
        fi
        echo "🔍 ${UPDATE_TITLES[${name}]}"
        # A subshell, so that `set -e` stops this update at its first failure but not the others
        set +e
        (
            set -e
            "update_${name//-/_}" "${FILES[@]}"
        )
        status="${?}"
        set -e
        if [[ "${status}" -ne 0 ]]; then
            warn "${name}: failed"
            failed+=("${name}")
        fi
        if [[ "${name}" == submodules ]]; then
            after="$(shared_commit)"
            if [[ "${after}" != "${before}" && -x "${SHARED_DIR}/scripts/update.sh" ]]; then
                echo "🔄 Starting again, as the new version of this script"
                [[ "${UPDATE_SUMMARY_FILE}" != "${TEMP_DIR}/"* ]] || unset UPDATE_SUMMARY_FILE
                [[ "${UPDATE_NOTES_FILE}" != "${TEMP_DIR}/"* ]] || unset UPDATE_NOTES_FILE
                rm -rf "${TEMP_DIR}"
                UPDATE_RESTARTED=true exec "${SHARED_DIR}/scripts/update.sh" "${@}"
            fi
        fi
    done

    if [[ -s "${UPDATE_NOTES_FILE}" ]]; then
        echo "ℹ️  Found but not applied:"
        sed 's/^/  - /' "${UPDATE_NOTES_FILE}"
    fi
    for check in "${CHECKS[@]}"; do
        "${check}" || failed_checks=$((failed_checks + 1))
    done
    [[ "${#failed[@]}" -eq 0 ]] || warn "Not updated, see their output: ${failed[*]}"
    if [[ "${#PROTECTED[@]}" -gt 0 ]]; then
        after="$(fingerprint_protected)"
        [[ "${after}" == "${UPDATE_PROTECTED_BEFORE}" ]] || die "An update changed a protected file, which must never happen: ${PROTECTED[*]}"
    fi
    [[ "${failed_checks}" -eq 0 ]] || die "The updated versions are not consistent"
    echo "✅ Updated. Run the gate to prove the result"
}

declare -A CHOSEN=()
main "${@}"
