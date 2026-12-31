# shellcheck shell=bash
# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# SC2153, SC2154: FILES, PINS and PIN_FILES are set by update.sh and 20-images.sh
# shellcheck disable=SC2153,SC2154,SC2310
#
# The versions of Java and Maven, kept the same everywhere: <java-release> and <maven-release> in the pom.xml files, java-version and
# maven-version in the workflows, and the eclipse-temurin and maven images.
#
# After 20-images.sh, which moves those images within their major: this makes the rest follow them. A new major of Java moves
# everything at once, and only when every image that the project uses exists for it.
set -euo pipefail
shopt -s inherit_errexit

add_update java "Java and Maven" '*pom.xml'

# The new pin for an image of the old Java version: the pin, then the two versions
image_for_java() {
    local pin="${1}" old="${2}" new="${3}" tag suffix wanted tags
    tag="${pin#*:}"
    if [[ "${pin}" == maven:* ]]; then
        wanted="${tag/-eclipse-temurin-${old}/-eclipse-temurin-${new}}"
        tags="$(image_tags maven)" || return 1
        grep -qxF "${wanted}" <<< "${tags}" || return 1
    else
        suffix="-${tag#*-}"
        tags="$(image_tags eclipse-temurin)" || return 1
        wanted="$(sed -nE "s/^(${new}(\.[0-9]+)*_[0-9]+)${suffix//./\\.}$/\1/p" <<< "${tags}" | highest_version || true)"
        [[ -n "${wanted}" ]] || return 1
        wanted+="${suffix}"
    fi
    echo "${pin%%:*}:${wanted}"
}

# Replaces a version in the pom.xml files and in the workflows: the name (java or maven), then the new version. Reports it once.
set_version() {
    local name="${1}" new="${2}" old
    old="$(cat "${POMS[@]}" "${WORKFLOWS[@]}" | grep -oP "(<${name}-release>|^\s*${name}-version:\s*[\"'])\K[0-9.]+" | sort -V | head -n 1 || true)"
    [[ -n "${old}" ]] || return 0
    sed -i -E "s|(<${name}-release>)[0-9.]+(</${name}-release>)|\1${new}\2|" "${POMS[@]}"
    if [[ "${#WORKFLOWS[@]}" -gt 0 ]]; then
        sed -i -E "s|^(\s*${name}-version:\s*[\"'])[0-9.]+([\"'])|\1${new}\2|" "${WORKFLOWS[@]}"
    fi
    report "${name}" "${old}" "${new}"
}

update_java() {
    local current latest pin new pins maven tags i
    local -a old_pins=() new_pins=()
    POMS=("${@}")
    find_files '.github/workflows/*.yml' '.github/workflows/*.yaml'
    WORKFLOWS=("${FILES[@]}")
    pinned_images # in 20-images.sh: sets PINS and PIN_FILES

    current="$(grep -hoP '<java-release>\K[0-9]+' "${POMS[@]}" | head -n 1 || true)"
    if [[ -n "${current}" && -v "HOLD[java]" ]]; then
        echo "  java: held by update.conf: ${HOLD[java]}"
    elif [[ -n "${current}" ]]; then
        latest="$(curl_get https://api.adoptium.net/v3/info/available_releases | jq -r '.most_recent_feature_release // empty')"
        [[ "${latest}" =~ ^[0-9]+$ ]] || return 1
        if [[ "${latest}" -gt "${current}" ]]; then
            pins="$(grep -E "^(eclipse-temurin:${current}[._-]|maven:.*-eclipse-temurin-${current}(\$|-))" <<< "${PINS}" || true)"
            while IFS= read -r pin; do
                [[ -n "${pin}" ]] || continue
                if ! new="$(image_for_java "${pin}" "${current}" "${latest}")"; then
                    note "java: ${latest} is out, but ${pin} has no image for it yet"
                    latest="${current}"
                    break
                fi
                old_pins+=("${pin}")
                new_pins+=("${new}")
            done <<< "${pins}"
        fi
        if [[ "${latest}" -gt "${current}" ]]; then
            for i in "${!old_pins[@]}"; do replace_text "${old_pins[${i}]}" "${new_pins[${i}]}" "${PIN_FILES[@]}"; done
        else
            latest="${current}"
        fi
        set_version java "${latest}"
    fi

    maven="$(grep -oP '^maven:\K[0-9]+\.[0-9]+\.[0-9]+' <<< "${PINS}" | sort -V | tail -n 1 || true)"
    if [[ -z "${maven}" ]]; then
        # No image to follow: the newest version with the same major
        maven="$(grep -hoP '<maven-release>\K[0-9]+' "${POMS[@]}" | head -n 1 || true)"
        [[ -n "${maven}" ]] || return 0
        tags="$(image_tags maven)"
        maven="$(grep -E "^${maven}\.[0-9]+\.[0-9]+$" <<< "${tags}" | highest_version || true)"
        [[ -n "${maven}" ]] || return 1
    fi
    set_version maven "${maven}"
}
