# shellcheck shell=bash
# shellcheck disable=SC2310  # a lookup that fails is handled where it is called
#
# Playwright in the Dockerfiles, where `npx playwright@1.2.3 install-deps` installs what its browsers need, or `ARG PLAYWRIGHT_VERSION=1.2.3`
# is the version for ai-sandbox's `playwright` layer. It gets the version that a
# package.json pins, so that the browsers fit the tests, or the newest one if there is none. After 60-npm.sh, which moves that pin.
set -euo pipefail
shopt -s inherit_errexit

add_update playwright "Playwright in the Dockerfiles" '*Dockerfile'

update_playwright() {
    local old new="" pinned="" pattern='((?<![\w/-])playwright@|^ARG PLAYWRIGHT_VERSION=)\K[0-9]+\.[0-9]+\.[0-9]+'
    old="$(grep -hoP "${pattern}" "${@}" | sort -V | head -n 1 || true)"
    [[ -n "${old}" ]] || return 0
    if [[ -v "HOLD[playwright]" ]]; then
        echo "  playwright: held by update.conf: ${HOLD[playwright]}"
        return 0
    fi
    find_files '*package.json'
    # shellcheck disable=SC2154  # FILES is set by find_files
    if [[ "${#FILES[@]}" -gt 0 ]]; then
        new="$(jq -r '(.dependencies + .devDependencies)["@playwright/test"] // empty' "${FILES[@]}" | grep -xE '[0-9]+\.[0-9]+\.[0-9]+' | sort -V | tail -n 1 || true)"
    fi
    if [[ -n "${new}" ]]; then
        pinned=true
    else
        new="$(curl_get https://registry.npmjs.org/playwright/latest | jq -r '.version // empty')"
    fi
    if [[ ! "${new}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        warn "playwright: no stable version found"
        return 1
    fi
    [[ -n "${pinned}" ]] || is_newer "${new}" "${old}" || new="${old}"
    NEW="${new}" perl -pi -e 's/((?<![\w\/-])playwright\@|^ARG PLAYWRIGHT_VERSION=)\K[0-9]+\.[0-9]+\.[0-9]+/$ENV{NEW}/g' -- "${@}"
    report playwright "${old}" "${new}"
}
