# shellcheck shell=bash
# npm audit, on the packages that each project's lock file brings into what is released: not on those for development only.

add_step npm "npm audit on the released packages" '*package-lock.json'

step_npm() {
    local image lock
    local -a DOCKER_ARGS=()
    image="$(project_image node)"
    for lock in "${@}"; do
        # shellcheck disable=SC2034,SC2154  # used by run_image, set by gate.sh
        DOCKER_ARGS=(-u "${HOST_USER}" -e HOME=/tmp -w "/repo/$(dirname "${lock}")")
        run_image "${image}" npm audit --omit=dev
    done
}
