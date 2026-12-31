# shellcheck shell=bash
# shellcheck disable=SC2310  # a lookup that fails is handled where it is called
#
# Playwright in the Dockerfiles, where `npx playwright@1.2.3 install-deps` installs what its browsers need.
set -euo pipefail
shopt -s inherit_errexit

add_update playwright "Playwright in the Dockerfiles" '*Dockerfile'

update_playwright() {
    local old new pattern='(?<![\w/-])playwright@\K[0-9]+\.[0-9]+\.[0-9]+'
    old="$(grep -hoP "${pattern}" "${@}" | sort -V | head -n 1 || true)"
    [[ -n "${old}" ]] || return 0
    if [[ -v "HOLD[playwright]" ]]; then
        echo "  playwright: held by update.conf: ${HOLD[playwright]}"
        return 0
    fi
    new="$(curl_get https://registry.npmjs.org/playwright/latest | jq -r '.version // empty')"
    if [[ ! "${new}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        warn "playwright: no stable version found"
        return 1
    fi
    is_newer "${new}" "${old}" || new="${old}"
    NEW="${new}" perl -pi -e 's/(?<![\w\/-])playwright\@\K[0-9]+\.[0-9]+\.[0-9]+/$ENV{NEW}/g' -- "${@}"
    report playwright "${old}" "${new}"
}
