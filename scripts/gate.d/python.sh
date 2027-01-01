# shellcheck shell=bash
# shellcheck disable=SC2154  # SHARED and the settings are from gate.sh
# Ruff, on every Python file: with python/ruff.toml for production code, and the more relaxed python/ruff-scripts.toml for scripts.

add_step python "Ruff on the Python files" '*.py'

# A script is a file in one of these directories, at any depth. The project's gate.conf can say otherwise, and its PYTHON_PRODUCTION wins
is_python_script() {
    local file="${1}" pattern
    # shellcheck disable=SC2053  # the project's patterns are patterns
    for pattern in "${PYTHON_PRODUCTION[@]}"; do [[ "${file}" != ${pattern} ]] || return 1; done
    # shellcheck disable=SC2053
    for pattern in "${PYTHON_SCRIPTS[@]}"; do [[ "${file}" != ${pattern} ]] || return 0; done
    [[ "/${file}" =~ /(scripts|tests|\.claude|\.github)/ ]]
}

step_python() {
    local file failed=0
    local -a production=() scripts=()
    for file in "${@}"; do
        if is_python_script "${file}"; then scripts+=("${file}"); else production+=("${file}"); fi
    done
    run_ruff "production code" python/ruff.toml "${production[@]}" || failed=1
    run_ruff "scripts" "" "${scripts[@]}" || failed=1
    return "${failed}"
}

run_ruff() {
    local kind="${1}" rules
    # RULES[python] is for production code
    if [[ -n "${2}" ]]; then rules="$(rules_for python "${2}")" || return 1; else rules="${SHARED}/python/ruff-scripts.toml"; fi
    shift 2
    [[ "${#}" -gt 0 ]] || return 0
    echo "${#} files of ${kind}, with ${rules}:"
    # --force-exclude: the rules' `exclude` also applies to files that are named, as all are here
    run_image ruff check --no-cache --force-exclude --config "${rules}" "${@}"
}
