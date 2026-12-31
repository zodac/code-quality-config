# shellcheck shell=bash
# actionlint, on every GitHub workflow. It also runs ShellCheck on their `run:` blocks.

add_step workflows "actionlint on the GitHub workflows" '.github/workflows/*.yml' '.github/workflows/*.yaml'

step_workflows() {
    local rules
    rules="$(rules_for workflows github-actions/actionlint.yaml)"
    run_image actionlint -no-color -config-file "${rules}" "${@}"
}
