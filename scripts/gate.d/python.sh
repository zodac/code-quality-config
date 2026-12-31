# shellcheck shell=bash
# Ruff, on every Python file.

add_step python "Ruff on the Python files" '*.py'

step_python() {
    local rules
    rules="$(rules_for python python/ruff.toml)"
    # --force-exclude: the rules' `exclude` also applies to files that are named, as all are here
    run_image ruff check --no-cache --force-exclude --config "${rules}" "${@}"
}
