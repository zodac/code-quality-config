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

    local plugin name limit
    # shellcheck disable=SC2154  # in lib/images.sh
    for plugin in "${ESLINT_PLUGINS[@]}"; do
        name="${plugin%@*}"
        if [[ "${name}" == typescript ]]; then
            # @typescript-eslint supports a new version of TypeScript later: `>=4.8.4 <6.1.0`
            limit="$(curl_get https://registry.npmjs.org/@typescript-eslint%2fparser/latest | jq -r .peerDependencies.typescript | grep -oP '<\K[0-9.]+$')"
            new="$(curl_get https://registry.npmjs.org/typescript | jq -r '.versions | keys[]' | stable_only | while IFS= read -r version; do
                ! is_newer "${limit}" "${version}" || echo "${version}"
            done | highest_version || true)"
        else
            new="$(curl_get "https://registry.npmjs.org/${name/\//%2f}/latest" | jq -r .version)"
        fi
        [[ "${new}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
        sed -i "s|\"${name}@[^\"]*\"|\"${name}@${new}\"|" scripts/lib/images.sh
        report "${name}" "${plugin##*@}" "${new}"
    done
}
