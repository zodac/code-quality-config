# shellcheck shell=bash
# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# shellcheck disable=SC2310
#
# npm packages, direct and indirect, within what package.json allows. New majors are reported. After 20-images.sh, as it runs in the version
# of Node.js that the project's Dockerfiles have by then.
#
# @playwright/test is pinned exactly in projects that run it in Playwright's Docker image, as the two must have the same version. It only
# moves once that image exists.
set -euo pipefail
shopt -s inherit_errexit

add_update npm "npm packages" '*package-lock.json'

follow_playwright() {
    local package="${1}" current newest
    current="$(jq -r '(.dependencies + .devDependencies)["@playwright/test"] // empty' "${package}")"
    [[ "${current}" =~ ^[0-9] ]] || return 0
    newest="$(curl_get https://registry.npmjs.org/@playwright/test/latest | jq -r .version)" || return 1
    if ! curl_get -o /dev/null -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
        "https://mcr.microsoft.com/v2/playwright/manifests/v${newest}-noble"; then
        warn "Playwright ${newest} has no Docker image yet, leaving ${current}"
    elif is_newer "${newest}" "${current}"; then
        VERSION="${newest}" perl -pi -e 's/("\@playwright\/test":\s*")[^"]+/$1$ENV{VERSION}/' "${package}"
    fi
}

update_npm() {
    local lock dir image before name old new latest outdated
    image="$(project_image node)"
    for lock in "${@}"; do
        dir="$(dirname "${lock}")"
        before="$(<"${lock}")"
        follow_playwright "${dir}/package.json" || warn "Playwright's version was not found"
        # shellcheck disable=SC2154  # HOST_USER is set by common.sh
        docker run --rm --quiet -u "${HOST_USER}" -e HOME=/tmp -v "${PWD}/${dir}:/src" -w /src "${image}" \
            npm update --save --package-lock-only --ignore-scripts --no-audit --no-fund >/dev/null
        while read -r name new; do
            old="$(jq -r --arg name "node_modules/${name}" '.packages[$name].version // "new"' <<< "${before}")"
            report "${name}" "${old}" "${new}"
        done < <(jq -r '.packages as $all | $all[""] | ((.dependencies // {}) + (.devDependencies // {})) | keys[]
            | "\(.) \($all["node_modules/" + .].version)"' "${lock}" || true)
        # It exits with 1 when it finds any
        outdated="$(docker run --rm --quiet -u "${HOST_USER}" -e HOME=/tmp -v "${PWD}/${dir}:/src:ro" -w /src "${image}" npm outdated --json || true)"
        while read -r name new latest; do
            [[ -z "${name}" ]] || note "${name}: new version ${latest} (now ${new})"
        done < <(jq -r 'to_entries[] | select(.value.wanted != .value.latest) | "\(.key) \(.value.wanted) \(.value.latest)"' <<< "${outdated}" || true)
    done
}
