# shellcheck shell=bash
# An example of a step of the project's own.

# The name, and what it does. With git pathspecs behind it ('*.sql'), it only runs if there are such files, and gets their names as
# its arguments.
add_step smoke "Starts the application"

# step_<name>. It runs from the root of the project, and stops at the first command that fails: that is a failed step.
step_smoke() {
    docker build --tag example:smoke .
    docker run --rm example:smoke --version
}
