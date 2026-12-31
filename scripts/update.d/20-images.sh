# shellcheck shell=bash
# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# shellcheck disable=SC2310
#
# Docker images: the FROM lines of every Dockerfile, and in the files of IMAGE_FILES (update.conf) any "image:version" in quotes,
# or `image: image:version` as in Compose files.
#
# An image moves to the newest version with the same major, the same number of parts (1.27 stays X.Y) and the same suffix
# (-alpine). Everything that pins the same image moves together, to the newest version that exists for all of their suffixes:
# golang:1.27.5-alpine and golang:1.27.5-trixie never drift apart. Those with a digest get the digest of the new version.

# shellcheck disable=SC2154  # FILES and IMAGE_FILES are set by update.sh
set -euo pipefail
shopt -s inherit_errexit

add_update images "Docker images"

# With a letter in it, unlike the ports in "8080:80"
IMAGE_NAME='(?=[0-9._/-]*[a-z])[a-z0-9][a-z0-9./_-]*'
VERSION_TAG='v?[0-9]+([._][0-9]+)*([.-][A-Za-z0-9._-]+)?'

# Every image:tag, one per line, that the files pin
pinned_images() {
    local -a dockerfiles=() others=()
    find_files '*Dockerfile'
    dockerfiles=("${FILES[@]}")
    if [[ "${#IMAGE_FILES[@]}" -gt 0 ]]; then
        find_files "${IMAGE_FILES[@]}"
        others=("${FILES[@]}")
    fi
    PIN_FILES=("${dockerfiles[@]}" "${others[@]}")
    PINS=""
    if [[ "${#dockerfiles[@]}" -gt 0 ]]; then
        PINS+="$(grep -hoP "^FROM\s+(--platform=\S+\s+)?\K${IMAGE_NAME}:${VERSION_TAG}(@sha256:[0-9a-f]{64})?(?=\s|$)" "${dockerfiles[@]}" || true)"$'\n'
        PINS+="$(grep -hoP "^#\s*syntax=\K${IMAGE_NAME}:${VERSION_TAG}(@sha256:[0-9a-f]{64})?(?=\s|$)" "${dockerfiles[@]}" || true)"$'\n'
    fi
    if [[ "${#others[@]}" -gt 0 ]]; then
        PINS+="$(grep -hoP "[\"']\K${IMAGE_NAME}:${VERSION_TAG}(@sha256:[0-9a-f]{64})?(?=[\"'])" "${others[@]}" || true)"$'\n'
        PINS+="$(grep -hoP "^\s*(-\s+)?image:\s+\K${IMAGE_NAME}:${VERSION_TAG}(@sha256:[0-9a-f]{64})?(?=\s|$)" "${others[@]}" || true)"
    fi
    PINS="$(sort -u <<< "${PINS}" | sed '/^$/d')"
}

# Splits a tag into PREFIX (v), VERSION and SUFFIX (-alpine)
split_tag() {
    [[ "${1}" =~ ^(v?)([0-9]+([._][0-9]+)*)(.*)$ ]] || return 1
    PREFIX="${BASH_REMATCH[1]}"
    VERSION="${BASH_REMATCH[2]}"
    SUFFIX="${BASH_REMATCH[4]}"
}

# The pattern of the versions that can replace one. A Temurin tag (27.0.1_9) gets any number of parts, as its patches have more.
shape_of() {
    if [[ "${1}" == *_* ]]; then echo '[0-9]+(\.[0-9]+)*_[0-9]+'; else sed -E 's/[0-9]+/[0-9]+/g; s/\./\\./g' <<< "${1}"; fi
}

# Moves the pins of one image that have the same major and shape: the image, its tags on the registry, then the pins
move_image() {
    local image="${1}" tags="${2}" pin tag digest new_digest shape candidates="" found newest="" highest current=""
    shift 2
    for pin in "${@}"; do
        tag="${pin#"${image}:"}"
        split_tag "${tag%@*}"
        shape="$(shape_of "${VERSION}")"
        [[ -z "${current}" ]] || ! is_newer "${current}" "${VERSION}" || VERSION="${current}"
        current="${VERSION}"
        found="$(sed -nE "s/^${PREFIX}(${shape})${SUFFIX//./\\.}$/\1/p" <<< "${tags}" | sort -u)"
        if [[ -z "${candidates}" ]]; then candidates="${found}"; else candidates="$(comm -12 <(echo "${candidates}") <(echo "${found}") || true)"; fi
    done
    newest="$(grep -E "^${current%%[._]*}([._]|$)" <<< "${candidates}" | highest_version || true)"
    if [[ -z "${newest}" ]]; then
        warn "${image}: no version exists for all of: ${*#"${image}:"}"
        return 1
    fi
    highest="$(highest_version <<< "${candidates}")"
    if [[ "${highest%%[._]*}" != "${current%%[._]*}" ]]; then
        note "${image}: new major version ${highest} (now ${newest})"
    fi
    if is_newer "${current}" "${newest}"; then newest="${current}"; fi
    for pin in "${@}"; do
        tag="${pin#"${image}:"}"
        digest=""
        [[ "${tag}" != *@* ]] || digest="${tag#*@}"
        tag="${tag%@*}"
        split_tag "${tag}"
        local new="${PREFIX}${newest}${SUFFIX}"
        if [[ -z "${digest}" ]]; then
            [[ "${new}" == "${tag}" ]] || replace_text "${pin}" "${image}:${new}" "${PIN_FILES[@]}" || return 1
        elif ! new_digest="$(image_digest "${image}" "${new}")"; then
            # Never a new version with the old digest
            warn "${image}:${new}: its digest was not found, leaving ${tag}"
            continue
        elif [[ "${new_digest}" != "${digest}" ]]; then
            replace_text "${pin}" "${image}:${new}@${new_digest}" "${PIN_FILES[@]}" || return 1
            [[ "${new}" != "${tag}" ]] || report "${image}:${tag} (rebuilt)" "${digest:7:12}" "${new_digest:7:12}"
        fi
        report "${image}" "${tag}" "${new}"
    done
}

# The project's own image, as `owner/repository` in lower case: its release sets that version, in an example for users
own_image() {
    local repository="${GITHUB_REPOSITORY:-}"
    if [[ -z "${repository}" ]]; then
        repository="$(git remote get-url origin 2> /dev/null | sed -nE 's#^.*[:/]([^:/]+/[^/]+)$#\1#p' || true)"
        repository="${repository%.git}"
    fi
    echo "${repository,,}"
}

update_images() {
    local pin image key tags own failed=0
    local -a images=() keys=() pins=()
    local -A groups=()
    pinned_images
    [[ -n "${PINS}" ]] || return 0
    mapfile -t images < <(sed -E 's/:[^:@]+(@.*)?$//' <<< "${PINS}" | sort -u || true)
    own="$(own_image)"
    for image in "${images[@]}"; do
        if [[ "${image}" == "${own}" ]]; then
            echo "  ${image}: this project's own image, which its release sets"
            continue
        elif [[ -v "HOLD[${image}]" ]]; then
            echo "  ${image}: held by update.conf: ${HOLD[${image}]}"
            continue
        fi
        if ! tags="$(image_tags "${image}")" || [[ -z "${tags}" ]]; then
            warn "${image}: its versions could not be listed"
            failed=1
            continue
        fi
        groups=()
        while IFS= read -r pin; do
            [[ "${pin%%:*}" == "${image}" ]] || continue
            split_tag "$(sed -E 's/^[^:]+://; s/@.*$//' <<< "${pin}" || true)"
            key="${VERSION%%[._]*} $(shape_of "${VERSION}")"
            groups["${key}"]+="${pin}"$'\n'
        done <<< "${PINS}"
        mapfile -t keys < <(printf '%s\n' "${!groups[@]}" | sort || true)
        for key in "${keys[@]}"; do
            mapfile -t pins < <(sed '/^$/d' <<< "${groups[${key}]}" || true)
            move_image "${image}" "${tags}" "${pins[@]}" || failed=1
        done
    done
    return "${failed}"
}
