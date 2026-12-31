# shellcheck shell=bash
# hadolint, on every Dockerfile. It also runs ShellCheck on their RUN instructions.

add_step docker:hadolint "hadolint on the Dockerfiles" '*Dockerfile'

step_docker_hadolint() {
    local rules
    rules="$(rules_for docker:hadolint docker/.hadolint.yaml)"
    run_image hadolint hadolint --config "${rules}" "${@}"
}
