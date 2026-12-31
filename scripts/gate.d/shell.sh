# shellcheck shell=bash
# ShellCheck, on every shell script.

add_step shell "ShellCheck on the shell scripts" '*.sh'

step_shell() {
    local rules
    rules="$(rules_for shell shellscript/.shellcheckrc)"
    # The severity can't be set in a .shellcheckrc
    run_image shellcheck --rcfile "${rules}" --severity=style "${@}"
}
