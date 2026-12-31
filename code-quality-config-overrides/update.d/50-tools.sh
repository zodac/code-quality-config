# shellcheck shell=bash
# The tools in scripts/lib/images.sh that have no Docker image
set -euo pipefail

add_update tools "Tools without an image"

update_tools() {
    local new
    new="$(curl_get https://proxy.golang.org/golang.org/x/vuln/@latest | jq -r .Version)"
    [[ "${new}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    sed -i "s|^GOVULNCHECK_VERSION=.*|GOVULNCHECK_VERSION=\"${new}\"|" scripts/lib/images.sh
    # shellcheck disable=SC2154  # in lib/images.sh
    report govulncheck "${GOVULNCHECK_VERSION}" "${new}"

    new="$(curl_get https://registry.npmjs.org/eslint/latest | jq -r .version)"
    [[ "${new}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    sed -i "s|^ESLINT_VERSION=.*|ESLINT_VERSION=\"${new}\"|" scripts/lib/images.sh
    # shellcheck disable=SC2154  # in lib/images.sh
    report eslint "${ESLINT_VERSION}" "${new}"
}
