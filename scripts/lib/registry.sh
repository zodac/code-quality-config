# shellcheck shell=bash
# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# shellcheck disable=SC2310
#
# ------------------------------------------------------------------------------
# Lookups of newer versions, for update.sh and its modules: Docker registries and GitHub.
# ------------------------------------------------------------------------------

set -euo pipefail
shopt -s inherit_errexit

curl_get() { curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 "${@}"; }

github_get() {
    local -a auth=()
    [[ -z "${GITHUB_TOKEN:-}" ]] || auth=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    curl_get "${auth[@]}" "https://api.github.com/${1}"
}

# Not every project marks its release candidates as pre-releases (Maven didn't), so their names are checked as well
is_prerelease() {
    [[ "${1,,}" =~ (^|[^a-z0-9])(alpha|beta|rc|cr|snapshot|milestone|preview|pre|ea|nightly|canary|dev|next|unstable|m[0-9]+)[0-9]*([^a-z0-9]|$) ]] \
        || [[ "${1}" =~ [0-9](a|b|rc)[0-9]+$ ]] # Python's 3.0rc1
}

stable_only() {
    local version
    while IFS= read -r version; do
        [[ -z "${version}" ]] || is_prerelease "${version}" || echo "${version}"
    done
}

# The highest version of the list on stdin. The build number of a Temurin tag (27.0.1_9) ranks below a newer patch (27.0.1.1_4).
highest_version() { sed 's/_/+/' | sort -V | tail -n 1 | sed 's/+/_/'; }

# Whether the first version is higher than the second
is_newer() {
    local highest
    [[ "${1}" != "${2}" ]] || return 1
    highest="$(printf '%s\n%s\n' "${1}" "${2}" | highest_version)"
    [[ "${highest}" == "${1}" ]]
}

# The tag of a GitHub repository's latest stable release
latest_release() {
    local tag releases
    tag="$(github_get "repos/${1}/releases/latest" | jq -r '.tag_name // empty')" || return 1
    if [[ -z "${tag}" ]] || is_prerelease "${tag}"; then
        # The highest version, not the most recent: a fix for an old version can be released after a newer one
        releases="$(github_get "repos/${1}/releases?per_page=100" \
            | jq -r '.[] | select(.draft == false and .prerelease == false) | .tag_name')" || return 1
        tag="$(stable_only <<< "${releases}" | highest_version)"
    fi
    [[ -n "${tag}" ]] || return 1
    echo "${tag}"
}

# Splits an image's name into REGISTRY and REPOSITORY, and gets a TOKEN to read it without an account
open_registry() {
    local image="${1}" url
    case "${image}" in
        ghcr.io/*)
            REGISTRY="ghcr.io"
            REPOSITORY="${image#ghcr.io/}"
            url="https://ghcr.io/token?scope=repository:${REPOSITORY}:pull"
            ;;
        *.*/*)
            warn "${image}: its registry is not supported"
            return 1
            ;;
        *)
            REGISTRY="registry-1.docker.io"
            REPOSITORY="${image}"
            [[ "${image}" == */* ]] || REPOSITORY="library/${image}"
            url="https://auth.docker.io/token?service=registry.docker.io&scope=repository:${REPOSITORY}:pull"
            ;;
    esac
    TOKEN="$(curl_get "${url}" | jq -r '.token // empty')" || return 1
    [[ -n "${TOKEN}" ]]
}

# Every tag of an image. Docker Hub gives them all at once, GitHub in pages.
image_tags() {
    local path headers page
    open_registry "${1}" || return 1
    path="/v2/${REPOSITORY}/tags/list?n=100000"
    headers="$(mktemp)"
    while [[ -n "${path}" ]]; do
        page="$(curl_get -D "${headers}" -H "Authorization: Bearer ${TOKEN}" "https://${REGISTRY}${path}")" || {
            rm -f "${headers}"
            return 1
        }
        jq -r '.tags[]?' <<< "${page}"
        path="$(sed -nE 's/^link: <([^>]+)>; *rel="next".*/\1/Ip' "${headers}" | tr -d '\r')"
    done
    rm -f "${headers}"
}

# The digest that an image's tag points at now, for every platform
image_digest() {
    local digest
    open_registry "${1}" || return 1
    digest="$(curl_get -I -H "Authorization: Bearer ${TOKEN}" \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
        "https://${REGISTRY}/v2/${REPOSITORY}/manifests/${2}" | tr -d '\r' | sed -nE 's/^docker-content-digest: (sha256:[0-9a-f]{64})$/\1/Ip')" || return 1
    [[ -n "${digest}" ]] || return 1
    echo "${digest}"
}
