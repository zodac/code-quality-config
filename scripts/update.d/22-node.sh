# shellcheck shell=bash
# SC2154: FILES and PINS are set by update.sh and 20-images.sh
# shellcheck disable=SC2154
#
# node-version in the workflows, which follows the newest node image of the Dockerfiles. After 20-images.sh, which moves that image. Only full
# versions (26.15.1): a workflow that asks for a major gets its newest version anyway.
set -euo pipefail
shopt -s inherit_errexit

add_update node "Node.js in the workflows" '.github/workflows/*.yml' '.github/workflows/*.yaml'

update_node() {
    local old new pattern="^\s*(-\s+)?node-version:\s*[\"']?\K[0-9]+\.[0-9]+\.[0-9]+(?=[\"']?\s*(#|$))"
    old="$(grep -hoP "${pattern}" "${@}" | sort -V | head -n 1 || true)"
    [[ -n "${old}" ]] || return 0
    pinned_images # in 20-images.sh
    new="$(grep -oP '^node:\K[0-9]+\.[0-9]+\.[0-9]+' <<< "${PINS}" | sort -V | tail -n 1 || true)"
    [[ -n "${new}" ]] || return 0 # no image to follow
    NEW="${new}" perl -pi -e "s/${pattern}/\$ENV{NEW}/" -- "${@}"
    report "node-version" "${old}" "${new}"
}
