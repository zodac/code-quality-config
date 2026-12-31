# shellcheck shell=bash
# shellcheck disable=SC2154,SC2310  # FILES is set by find_files; a lookup that fails is handled where it is called
#
# ImageMagick's AppImage, by version and checksum: IMAGEMAGICK_VERSION="..." and IMAGEMAGICK_SHA256="..." in the script that installs it in
# CI, and `ENV IMAGEMAGICK_VERSION=...` in the sandbox's Dockerfile, which can't read that script. The two must stay the same.
set -euo pipefail
shopt -s inherit_errexit

IMAGEMAGICK_SCRIPT=".github/scripts/install_imagemagick.sh"

add_update imagemagick "ImageMagick" "${IMAGEMAGICK_SCRIPT}"
add_check check_imagemagick

imagemagick_pins() { grep -hoP "^(ENV )?IMAGEMAGICK_${1}=\"?\K[^\"\s]+" "${IMAGEMAGICK_FILES[@]}" | sort -u || true; }

find_imagemagick_files() {
    find_files "${IMAGEMAGICK_SCRIPT}" 'ai-sandbox-configuration/Dockerfile'
    IMAGEMAGICK_FILES=("${FILES[@]}")
}

update_imagemagick() {
    local old new sha256
    find_imagemagick_files
    old="$(imagemagick_pins VERSION | sort -V | head -n 1)"
    [[ -n "${old}" ]] || return 1
    new="$(latest_release ImageMagick/ImageMagick)"
    if is_newer "${new}" "${old}"; then
        # Up to 7.1.2-35 the name of the file had the compiler in it: -gcc-x86_64
        sha256="$(github_get "repos/ImageMagick/ImageMagick/releases/tags/${new}" \
            | jq -r --arg name "ImageMagick-${new}-x86_64.AppImage" '.assets[] | select(.name == $name) | .digest // empty')"
        if [[ ! "${sha256}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
            warn "ImageMagick ${new} has no ImageMagick-${new}-x86_64.AppImage with a checksum"
            return 1
        fi
        sed -i -E "s/^((ENV )?IMAGEMAGICK_VERSION=\"?)[^\"[:space:]]+/\1${new}/; s/^((ENV )?IMAGEMAGICK_SHA256=\"?)[^\"[:space:]]+/\1${sha256#sha256:}/
            s/(ImageMagick-[^ ]+)-gcc-(x86_64\.AppImage)/\1-\2/" "${IMAGEMAGICK_FILES[@]}"
    else
        new="${old}"
    fi
    report ImageMagick "${old}" "${new}"
}

check_imagemagick() {
    local name values
    [[ -f "${IMAGEMAGICK_SCRIPT}" ]] || return 0
    find_imagemagick_files
    for name in VERSION SHA256; do
        values="$(imagemagick_pins "${name}")"
        if [[ -z "${values}" || "${values}" == *$'\n'* ]]; then
            warn "IMAGEMAGICK_${name} is not the same in ${IMAGEMAGICK_FILES[*]}"
            return 1
        fi
    done
}
