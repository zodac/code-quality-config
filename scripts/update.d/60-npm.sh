# shellcheck shell=bash
# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# shellcheck disable=SC2310
#
# npm packages, direct and indirect, within what package.json allows, and with NPM_PINS=true also those it pins to one version. New majors are reported. After 20-images.sh, as it runs in the version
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

# Moves the packages that package.json pins to one version (1.2.3, without ^ or ~), which npm leaves alone: to the newest one of the same
# major that isn't above the package's own latest release
move_pins() {
    local package="${1}" name current data latest newest
    while read -r name current; do
        [[ "${name}" != "@playwright/test" ]] || continue # follow_playwright moves it
        if [[ -v "HOLD[${name}]" ]]; then
            echo "  ${name}: held by update.conf: ${HOLD[${name}]}"
            continue
        fi
        if ! data="$(curl_get -H 'Accept: application/vnd.npm.install-v1+json' "https://registry.npmjs.org/${name/\//%2f}")" \
            || ! latest="$(jq -er '."dist-tags".latest' <<< "${data}")"; then
            warn "${name}: its versions were not found"
            return 1
        fi
        # Deprecated versions are often withdrawn ones
        newest="$(jq -r '.versions | to_entries[] | select(.value.deprecated | not) | .key' <<< "${data}" | stable_only \
            | grep -E "^${current%%.*}\.[0-9]+\.[0-9]+$" | while IFS= read -r version; do is_newer "${version}" "${latest}" || echo "${version}"; done \
            | highest_version || true)"
        if [[ -n "${newest}" ]] && is_newer "${newest}" "${current}"; then
            NAME="${name}" VERSION="${newest}" perl -pi -e 's/^(\s*"\Q$ENV{NAME}\E":\s*")[0-9][^"]*"/$1$ENV{VERSION}"/' "${package}"
        fi
    done < <(jq -r '(.dependencies // {}) + (.devDependencies // {}) | to_entries[] | select(.value | test("^[0-9]+[.][0-9]+[.][0-9]+$")) | "\(.key) \(.value)"' "${package}" || true)
}

# Reports the packages whose newest version was not used: a new major, or one that package.json pins. Not with `npm outdated`, which finds
# nothing unless the packages are installed.
note_newer() {
    local lock="${1}" name current latest
    while read -r name current; do
        if ! latest="$(curl_get "https://registry.npmjs.org/${name/\//%2f}/latest" | jq -er .version)"; then
            warn "${name}: its newest version was not found"
        elif ! is_prerelease "${latest}" && is_newer "${latest}" "${current}"; then
            note "${name}: new version ${latest} (now ${current})"
        fi
    done < <(jq -r '.packages as $all | $all[""] | ((.dependencies // {}) + (.devDependencies // {})) | keys[]
        | . as $name | $all["node_modules/" + $name] | select(.link | not) | select((.resolved // "https://registry.npmjs.org/") | startswith("https://registry.npmjs.org/"))
        | "\($name) \(.version)"' "${lock}" || true)
}

update_npm() {
    local lock dir image before name old new
    image="$(project_image node)"
    for lock in "${@}"; do
        dir="$(dirname "${lock}")"
        before="$(<"${lock}")"
        follow_playwright "${dir}/package.json" || warn "Playwright's version was not found"
        # shellcheck disable=SC2154  # NPM_PINS is set by update.sh
        [[ "${NPM_PINS}" != true ]] || move_pins "${dir}/package.json"
        # shellcheck disable=SC2154  # HOST_USER is set by common.sh
        docker run --rm --quiet -u "${HOST_USER}" -e HOME=/tmp -v "${PWD}/${dir}:/src" -w /src "${image}" \
            npm update --save --package-lock-only --ignore-scripts --no-audit --no-fund >/dev/null
        while read -r name new; do
            old="$(jq -r --arg name "node_modules/${name}" '.packages[$name].version // "new"' <<< "${before}")"
            report "${name}" "${old}" "${new}"
        done < <(jq -r '.packages as $all | $all[""] | ((.dependencies // {}) + (.devDependencies // {})) | keys[]
            | "\(.) \($all["node_modules/" + .].version)"' "${lock}" || true)
        note_newer "${lock}"
    done
}
