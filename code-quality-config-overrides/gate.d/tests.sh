# shellcheck shell=bash
# The tests of the gate and of the updater

add_step tests "The tests of gate.sh and update.sh"

step_tests() {
    scripts/tests/run_tests.sh
}
