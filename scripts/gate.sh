#!/bin/bash
# ------------------------------------------------------------------------------
# Script Name:  gate.sh
#
# Description:  Runs every check that applies to the project. The checks ("steps") are the modules in scripts/gate.d, plus
#               the project's own in code-quality-config-overrides/gate.d. A step runs if the project has files for it, and
#               the project hasn't skipped it in code-quality-config-overrides/gate.conf.
#
#               The steps are independent, so they all run at the same time. A step that passes is one line; a step that
#               fails shows its output, and the others still finish.
#
#               scripts/README.md explains how a project configures, extends or replaces the steps.
#
# Usage:        code-quality-config/scripts/gate.sh [option...] [step...]
#
#               Steps are separated by spaces or commas. `docker` is every step whose name starts with `docker:`. A step
#               that is named runs even if gate.conf skips it, or if nothing changed. Default: every step that applies.
#
#               -a, --all       Every step that applies, even if gate.conf has CHANGED_ONLY=true (also: -f, --force)
#               -c, --changed   Only the steps whose files changed since the last X.Y.Z tag
#               -e, --exit-on-failure
#                               Stop everything at the first step that fails. Otherwise the other steps still finish
#               -l, --list      Show which steps would run, and why the others wouldn't, then stop
#               -q, --quiet     Show only the end of a failed step's output, and where the rest is
#               -v, --verbose   Show the output of the steps that pass too
#               -h, --help      Show this text
#
# Environment:  GATE_LOG_DIR    (optional) keep every step's log here. By default only those of a failed run are kept
#
# Requirements: bash 5.1+, docker, git, GNU coreutils
#
# Exit codes:   0 - everything that ran has passed
#               1 - a step failed, or the arguments or settings are wrong
#               130 - interrupted
# ------------------------------------------------------------------------------

# SC2310: the functions called in conditions here only answer yes or no, and stop the script themselves if they can't tell
# shellcheck disable=SC2310
set -euo pipefail
shopt -s inherit_errexit

# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=lib/images.sh
source "${SHARED_DIR}/scripts/lib/images.sh"

QUIET_LINES=40 # of a failed step's log
RUN_LABEL="code-quality-gate=${$}-${RANDOM}"

# ── For the modules ───────────────────────────────────────────────────────────

STEPS=()
declare -A STEP_TITLES=() STEP_PATHS=() STEP_ALSO=() STEP_AFTER=() STEP_ALONE=() STEP_IGNORES=()

# Adds a step: its name, what it does, and the git pathspecs of the files it is for. It runs the function step_<name>, with
# those files as its arguments (`:` and `-` in the name become `_`). Without pathspecs it always runs, with no arguments.
add_step() {
    local name="${1}" title="${2}"
    shift 2
    [[ "${name}" =~ ^[a-z0-9-]+(:[a-z0-9-]+)?$ ]] || die "'${name}' is not a valid name for a step"
    [[ ! -v "STEP_TITLES[${name}]" ]] || die "Two modules add the step '${name}'"
    STEPS+=("${name}")
    STEP_TITLES["${name}"]="${title}"
    STEP_PATHS["${name}"]="$(printf '%s\n' "${@}")"
}

# Adds pathspecs of files that a step isn't for, but whose changes can also make it fail: with CHANGED_ONLY it then runs too
also_runs_for() {
    local name="${1}"
    shift
    [[ "${#}" -gt 0 ]] || die "also_runs_for ${name} names no files"
    STEP_ALSO["${name}"]="$(printf '%s\n' "${@}")"
}

# With CHANGED_ONLY, lines that match one of these patterns (grep -E) aren't a change for a step: comments, for example
ignores_lines() {
    local name="${1}"
    shift
    [[ "${#}" -gt 0 ]] || die "ignores_lines ${name} has no patterns"
    STEP_IGNORES["${name}"]="$(printf '%s\n' "${@}")"
}

# Makes a step wait for others, if those run as well. It doesn't run if one of them fails.
runs_after() {
    local name="${1}"
    shift
    [[ "${#}" -gt 0 ]] || die "runs_after ${name} names no steps"
    STEP_AFTER["${name}"]="${*}"
}

# Makes a step wait until every other step is done, whether they passed or not, and nothing run beside it: to measure performance, for example
runs_alone() { STEP_ALONE["${1}"]=true; }

# Runs a command in a linter's image (a name in scripts/lib/images.sh, or any image), in the project's root, which is read-only.
# A step can have more options for `docker run`, in a `local -a DOCKER_ARGS`.
run_image() {
    local image="${IMAGES[${1}]:-${1}}"
    shift
    docker run --rm --init --quiet --label "${RUN_LABEL}" -v "${REPO_ROOT}:/repo:ro" -w /repo \
        "${DOCKER_ARGS[@]}" "${image}" "${@}"
}

# Scans an image that a step has built for known vulnerabilities. What the project ignores is in RULES[grype], and goes on top of the
# shared settings.
scan_image() {
    local cache group
    local -a DOCKER_ARGS=() configs=(--config "${SHARED}/docker/.grype.yaml")
    [[ ! -v "RULES[grype]" ]] || configs=(--config "${RULES[grype]}" "${configs[@]}")
    cache="$(cache_dir grype)"
    group="$(stat -c %g /var/run/docker.sock)"
    DOCKER_ARGS=(-u "${HOST_USER}" --group-add "${group}" --tmpfs /tmp:mode=1777 -e HOME=/tmp -e GRYPE_DB_CACHE_DIR=/grype-db
        -v "${cache}:/grype-db" -v /var/run/docker.sock:/var/run/docker.sock:ro)
    run_image grype "${configs[@]}" "docker:${1}"
}

# The rules file for a step: the project's (RULES in gate.conf) or else the shared one, whose path in this repository is given
rules_for() {
    local file="${RULES[${1}]:-${SHARED}/${2}}"
    [[ -f "${file}" ]] || die "The rules for '${1}' are missing: ${file}"
    echo "${file}"
}

# ── The project's settings ────────────────────────────────────────────────────

declare -A SKIP=() EXCLUDE=() RULES=()
CHANGED_ONLY=false
# shellcheck disable=SC2034  # used by gate.d/go.sh
GO_FLAGS="" # more of Go's flags, such as build tags
# Patterns of the Python files that are production code or scripts, where the directory doesn't tell
# shellcheck disable=SC2034  # used by gate.d/python.sh
PYTHON_PRODUCTION=() PYTHON_SCRIPTS=()
# shellcheck disable=SC2034  # used by gate.d/java.sh
MAVEN_GOALS=(clean install -Dall) # not verify: parent-pom runs PMD, SpotBugs, Javadoc and the mutation tests in the install phase
DOCKER_ARGS=()

# A setting for a step that doesn't exist is a mistake, or left over from a step that is gone: either way it does nothing
check_settings() {
    local name
    # shellcheck disable=SC2068  # names of steps, separated by spaces
    for name in "${!STEP_AFTER[@]}" "${!STEP_ALONE[@]}" "${!STEP_IGNORES[@]}" ${STEP_AFTER[@]}; do
        [[ -v "STEP_TITLES[${name}]" ]] || die "A module's runs_after, runs_alone or ignores_lines names '${name}', which is not a step (the steps are: ${STEPS[*]})"
    done
    for name in "${!SKIP[@]}" "${!EXCLUDE[@]}" "${!RULES[@]}"; do
        [[ "${name}" == "all" && -v "EXCLUDE[all]" || "${name}" == "grype" && -v "RULES[grype]" ]] || [[ -v "STEP_TITLES[${name}]" ]] || is_group "${name}" \
            || die "${OVERRIDES}/gate.conf has a setting for '${name}', which is not a step (the steps are: ${STEPS[*]})"
    done
    for name in "${!SKIP[@]}"; do
        [[ -n "${SKIP[${name}]}" ]] || die "${OVERRIDES}/gate.conf skips '${name}' without a reason: SKIP[${name}]=\"<why>\""
    done
}

is_group() {
    [[ " ${STEPS[*]}" == *" ${1}:"* ]]
}

# ── Which steps to run ────────────────────────────────────────────────────────

# Sets PATHS to a step's pathspecs, with what gate.conf excludes. Empty if the step isn't about files
paths_of() {
    local step="${1}" pattern
    local -a excluded=()
    PATHS=()
    [[ -n "${STEP_PATHS[${step}]}" ]] || return 0
    mapfile -t PATHS <<< "${STEP_PATHS[${step}]}"
    read -r -d '' -a excluded <<< "${EXCLUDE[all]:-} ${EXCLUDE[${step%%:*}]:-} ${EXCLUDE[${step}]:-}" || true
    for pattern in "${excluded[@]}"; do
        PATHS+=(":(exclude)${pattern}")
    done
}

# The newest release of the project, or nothing if it has none
last_release() {
    git tag --list --sort=-version:refname | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true
}

# Whether anything that matches the pathspecs has changed since a commit, committed or not
has_changed() {
    local since="${1}" changed
    shift
    changed="$(git diff --name-only "${since}" -- "${@}" && git ls-files --others --exclude-standard -- "${@}")" \
        || die "git could not tell what changed since ${since}"
    [[ -n "${changed}" ]]
}

# Whether a change of those files matters to a step: not if every line in it is one that the step ignores
matters_to() {
    local step="${1}" since="${2}" new diff
    shift 2
    has_changed "${since}" "${@}" || return 1
    [[ -n "${STEP_IGNORES[${step}]:-}" ]] || return 0
    # A file that is new, deleted, renamed, binary or has another mode always matters
    new="$(git diff --summary --no-renames "${since}" -- "${@}" && git ls-files --others --exclude-standard -- "${@}")" \
        || die "git could not tell what changed since ${since}"
    [[ -z "${new}" ]] || return 0
    diff="$(git diff --unified=0 --no-color --no-ext-diff --no-renames "${since}" -- "${@}")" || die "git could not tell what changed since ${since}"
    ! grep -q '^Binary files ' <<< "${diff}" || return 0
    diff="$(sed -nE '/^diff --git /,/^\+\+\+ /d; s/^[+-]//p' <<< "${diff}" | grep -vE '^[[:space:]]*$' || true)"
    diff="$(grep -vE -f <(echo "${STEP_IGNORES[${step}]}" || true) <<< "${diff}" || true)"
    [[ -n "${diff}" ]]
}

declare -A REASONS=() # why a step won't run; not set if it will

decide() {
    local step since=""
    local -a also=()
    if [[ "${CHANGED_ONLY}" == true && "${SHARED}" != "." ]]; then
        since="$(last_release)"
        # A change of the rules, of a linter's version or of the settings can affect any file
        if [[ -n "${since}" ]] && has_changed "${since}" "${SHARED}" "${OVERRIDES}" .github/scripts/lint_and_tests.sh ":(exclude)${OVERRIDES}/*.md"; then
            since=""
        fi
    fi
    for step in "${STEPS[@]}"; do
        paths_of "${step}"
        if [[ "${#PATHS[@]}" -gt 0 ]]; then
            find_files "${PATHS[@]}"
            if [[ "${#FILES[@]}" -eq 0 ]]; then
                REASONS["${step}"]="no files for it"
                continue
            fi
        fi
        if [[ "${#CHOSEN[@]}" -gt 0 ]]; then
            [[ -v "CHOSEN[${step}]" || -v "CHOSEN[${step%%:*}]" ]] || REASONS["${step}"]="not chosen"
        elif [[ -v "SKIP[${step}]" || -v "SKIP[${step%%:*}]" ]]; then
            REASONS["${step}"]="skipped by gate.conf: ${SKIP[${step}]:-${SKIP[${step%%:*}]:-}}"
        elif [[ -n "${since}" && "${#PATHS[@]}" -gt 0 ]] && ! matters_to "${step}" "${since}" "${PATHS[@]}"; then
            if [[ -n "${STEP_ALSO[${step}]:-}" ]]; then
                mapfile -t also <<< "${STEP_ALSO[${step}]}"
                ! matters_to "${step}" "${since}" "${also[@]}" || continue
            fi
            REASONS["${step}"]="nothing changed since ${since}"
        fi
    done
}

# ── Running them ──────────────────────────────────────────────────────────────

declare -A STEP_OF=() # the process of each running step
LOG_DIR=""
KEEP_LOGS=false

# Called in a subshell of its own, so that `set -e` stops a step at its first failure but not the others
run_step() {
    set -e
    local name="${1//[:-]/_}"
    FILES=()
    paths_of "${1}"
    [[ "${#PATHS[@]}" -eq 0 ]] || find_files "${PATHS[@]}"
    "step_${name}" "${FILES[@]}"
}

# Stops what is still running, and waits until each step has cleaned up after itself
stop_steps() {
    local step containers
    [[ "${#STEP_OF[@]}" -gt 0 ]] || return 0
    for step in "${!STEP_OF[@]}"; do
        # The step's process group: everything it has started
        kill -TERM -- "-${step}" 2>/dev/null || true
    done
    # Stopping the docker command doesn't always stop its container
    containers="$(docker ps --quiet --filter "label=${RUN_LABEL}")" || containers=""
    # shellcheck disable=SC2086  # one argument for each container
    [[ -z "${containers}" ]] || docker rm --force ${containers} >/dev/null 2>&1 || true
    wait "${!STEP_OF[@]}" 2>/dev/null || true
    STEP_OF=()
}

# shellcheck disable=SC2329  # called by a trap
clean_up() {
    stop_steps
    [[ "${KEEP_LOGS}" == true || -z "${LOG_DIR}" ]] || rm -rf "${LOG_DIR}"
}

show_result() {
    local step="${1}" result="${2}" seconds="${3}" log="${LOG_DIR}/${1}.log"
    if [[ "${result}" -eq 0 ]]; then
        if [[ "${VERBOSE}" == true ]]; then
            echo "── ${step} ──"
            cat "${log}"
        fi
        echo "✅ ${step} (${seconds}s)"
        return 0
    fi
    if [[ "${QUIET}" == true ]]; then
        echo "── ${step}: the last ${QUIET_LINES} lines of ${log} ──"
        tail -n "${QUIET_LINES}" "${log}"
    else
        echo "── ${step} ──"
        cat "${log}"
    fi
    echo "❌ ${step} (${seconds}s)"
}

declare -A RESULTS=() # of the steps that have finished
STARTED=()             # for each running step, the second it started at
WAITING=()             # the steps still to start

# Whether a step can start now. Sets BLOCKED if it never can, as a step that it needs has failed.
can_start() {
    local step="${1}" other
    local -a needed=()
    BLOCKED=""
    if [[ -v "STEP_ALONE[${step}]" ]]; then
        [[ "${#STEP_OF[@]}" -eq 0 ]] || return 1
        for other in "${WAITING[@]}"; do
            [[ -v "STEP_ALONE[${other}]" ]] || return 1
        done
    fi
    read -r -a needed <<< "${STEP_AFTER[${step}]:-}"
    for other in "${needed[@]}"; do
        [[ " ${TO_RUN[*]} " == *" ${other} "* ]] || continue
        if [[ "${RESULTS[${other}]:-0}" -ne 0 ]]; then BLOCKED="${other}"; fi
        [[ -v "RESULTS[${other}]" ]] || return 1
    done
    # Another that must be alone has just started
    for other in "${STEP_OF[@]}"; do
        [[ ! -v "STEP_ALONE[${other}]" ]] || return 1
    done
}

# Starts every step that can. Steps have a process group of their own (set -m), so that all of what they started can be stopped
start_steps() {
    local step progress=true
    local -a waiting=()
    while [[ "${progress}" == true ]]; do
        progress=false
        waiting=("${WAITING[@]}")
        for step in "${waiting[@]}"; do
            can_start "${step}" || continue
            mapfile -t WAITING < <(printf '%s\n' "${WAITING[@]}" | grep -vxF -- "${step}" || true)
            if [[ -n "${BLOCKED}" ]]; then
                echo "⏹️  ${step}: not run, as ${BLOCKED} failed"
                RESULTS["${step}"]=1
                NOT_RUN+=("${step}")
                progress=true
                continue
            fi
            set -m
            run_step "${step}" > "${LOG_DIR}/${step}.log" 2>&1 < /dev/null &
            set +m
            STEP_OF["${!}"]="${step}"
            STARTED["${!}"]="${SECONDS}"
        done
    done
}

run_steps() {
    local step finished result
    local -a failed=()
    TO_RUN=("${@}")
    WAITING=("${@}")
    NOT_RUN=()
    start_steps
    while [[ "${#STEP_OF[@]}" -gt 0 ]]; do
        finished=""
        result=0
        wait -n -p finished "${!STEP_OF[@]}" || result="${?}"
        step="${STEP_OF[${finished}]}"
        unset "STEP_OF[${finished}]"
        RESULTS["${step}"]="${result}"
        show_result "${step}" "${result}" "$((SECONDS - STARTED[finished]))"
        if [[ "${result}" -ne 0 ]]; then
            failed+=("${step}")
            if [[ "${FAIL_FAST}" == true ]]; then
                NOT_RUN+=("${STEP_OF[@]}" "${WAITING[@]}")
                stop_steps
                break
            fi
        fi
        start_steps
    done
    if [[ "${#failed[@]}" -gt 0 ]]; then
        KEEP_LOGS=true
        [[ "${#NOT_RUN[@]}" -eq 0 ]] || echo "⏹️  Not finished: ${NOT_RUN[*]}"
        echo "❌ Failed: ${failed[*]} (logs: ${LOG_DIR})" >&2
        return 1
    fi
    [[ "${#WAITING[@]}" -eq 0 ]] || die "These steps wait for each other: ${WAITING[*]}"
    echo "✅ Passed: ${*}"
}

# ── Entry point ───────────────────────────────────────────────────────────────

usage() {
    sed -n '/^# Description:/,/^# Exit codes:/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

FAIL_FAST=false
LIST=false
QUIET=false
VERBOSE=false
changed_only="" # from the options, which win over gate.conf
declare -A CHOSEN=()

names=()
while [[ "${#}" -gt 0 ]]; do
    case "${1}" in
        -a | --all | -f | --force) changed_only=false ;;
        -c | --changed) changed_only=true ;;
        -e | --exit-on-failure) FAIL_FAST=true ;;
        -l | --list) LIST=true ;;
        -q | --quiet) QUIET=true ;;
        -v | --verbose) VERBOSE=true ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*) die "Unknown option '${1}' (see --help)" ;;
        *)
            IFS=', ' read -r -a more <<< "${1}"
            names+=("${more[@]}")
            ;;
    esac
    shift
done

load_modules gate.d
load_settings gate.conf
check_settings
CHANGED_ONLY="${changed_only:-${CHANGED_ONLY}}"

for name in "${names[@]}"; do
    [[ -v "STEP_TITLES[${name}]" ]] || is_group "${name}" || die "Unknown step '${name}' (the steps are: ${STEPS[*]})"
    CHOSEN["${name}"]=true
done

decide
to_run=()
for step in "${STEPS[@]}"; do
    if [[ ! -v "REASONS[${step}]" ]]; then
        to_run+=("${step}")
        [[ "${LIST}" == false ]] || echo "▶  ${step}: ${STEP_TITLES[${step}]}"
    elif [[ "${LIST}" == true || "${REASONS[${step}]}" == skipped* || "${#CHOSEN[@]}" -gt 0 && "${REASONS[${step}]}" == "no files"* ]]; then
        [[ "${LIST}" == false && "${#CHOSEN[@]}" -gt 0 && ! -v "CHOSEN[${step}]" ]] || echo "⏭️  ${step}: ${REASONS[${step}]}"
    fi
done
[[ "${LIST}" == false ]] || exit 0
if [[ "${#to_run[@]}" -eq 0 ]]; then
    echo "✅ Nothing to check"
    exit 0
fi

trap clean_up EXIT
trap 'echo "❌ Interrupted" >&2; exit 130' INT TERM
if [[ -n "${GATE_LOG_DIR:-}" ]]; then
    LOG_DIR="${GATE_LOG_DIR}"
    KEEP_LOGS=true
    mkdir -p "${LOG_DIR}"
else
    LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gate-${REPO_ROOT##*/}.XXXXXX")"
fi
echo "Checking: ${to_run[*]}"
run_steps "${to_run[@]}"
