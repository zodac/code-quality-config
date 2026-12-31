# shellcheck shell=bash
# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# shellcheck disable=SC2310
#
# Debian, Ubuntu and Alpine packages, pinned as name="version" between `# BEGIN DEBIAN PACKAGES` and `# END DEBIAN PACKAGES` in a Dockerfile
# (or UBUNTU, or ALPINE). A block's versions come from the image that its build stage starts FROM. If one of its packages has none, the whole
# block stays as it is, as half of it could not be installed together.
#
# The sandbox's Dockerfile is not here but in 40-sandbox.sh.

set -euo pipefail
shopt -s inherit_errexit

add_update packages "Debian, Ubuntu and Alpine packages" '*Dockerfile' ':(exclude)ai-sandbox-configuration/*'

# One line for each package: the line of its block's start, the image of its stage, and its name
pinned_packages() {
    awk '
        /^FROM / { image = $2; if (image ~ /^--platform/) image = $3 }
        /^# BEGIN (DEBIAN|UBUNTU|ALPINE) PACKAGES/ { block = NR }
        /^# END (DEBIAN|UBUNTU|ALPINE) PACKAGES/ { block = 0 }
        block && match($0, /^[ \t]+[a-z0-9][a-z0-9.+-]*="/) {
            name = substr($0, RSTART, RLENGTH - 2)
            gsub(/[ \t]/, "", name)
            print block, image, name
        }' "${1}"
}

# "name version" for each package that an image can install. Docker's own packages are found too, in their repository.
package_versions() {
    local image="${1}"
    shift
    # shellcheck disable=SC2016  # expanded by the container's shell
    docker run --rm --quiet --user root --entrypoint sh "${image}" -euc '
        if [ -f /etc/alpine-release ]; then
            apk update --quiet
            for name in "$@"; do
                echo "${name}:"
                # Every version in the repositories, as `name-1.2.3-r0`
                apk search --exact "${name}" | sort -V | tail -n 1 | sed "s/^.*-\([^-]*-r[0-9]*\)$/  Candidate: \1/"
            done
            exit 0
        fi
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq >/dev/null
        case " $* " in *" docker-"* | *" containerd.io "*)
            apt-get install -yqq --no-install-recommends ca-certificates curl >/dev/null 2>&1
            . /etc/os-release
            install -m 0755 -d /etc/apt/keyrings
            curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
            echo "deb [signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" \
                > /etc/apt/sources.list.d/docker.list
            apt-get update -qq >/dev/null
        esac
        apt-cache policy "$@"' _ "${@}" \
        | awk '/^[a-z0-9]/ { name = $1; sub(/:$/, "", name) } /Candidate:/ && $2 != "(none)" { print name, $2 }'
}

update_block() {
    local file="${1}" block="${2}" image="${3}" versions name old new
    shift 3
    if [[ "${image}" == *'$'* || "${image}" != *:* ]]; then
        warn "${file}:${block}: its stage starts from '${image}', not from an image with a version, skipping"
        return 1
    fi
    versions="$(package_versions "${image}" "${@}")" || return 1
    for name in "${@}"; do
        if ! grep -q "^${name//./\\.} " <<< "${versions}"; then
            warn "${file}: ${image} has no package '${name}', leaving the whole block"
            return 1
        fi
    done
    for name in "${@}"; do
        new="$(awk -v name="${name}" '$1 == name { print $2 }' <<< "${versions}")"
        # Only in this block, as another stage can have the same package from another release
        old="$(BLOCK="${block}" NAME="${name}" NEW="${new}" perl -i -ne '
            $in = 1 if $. == $ENV{BLOCK};
            $in = 0 if /^# END (DEBIAN|UBUNTU|ALPINE) PACKAGES/;
            print STDERR $2 if $in && s/^(\s+\Q$ENV{NAME}\E=")([^"]*)"/$1$ENV{NEW}"/;
            print;' "${file}" 2>&1)"
        report "${name} (${file})" "${old}" "${new}"
    done
}

update_packages() {
    local file list failed=0 block image
    local -a blocks=() names=()
    for file in "${@}"; do
        list="$(pinned_packages "${file}")"
        [[ -n "${list}" ]] || continue
        mapfile -t blocks < <(cut -d ' ' -f 1,2 <<< "${list}" | sort -un || true)
        for block in "${blocks[@]}"; do
            read -r block image <<< "${block}"
            mapfile -t names < <(awk -v block="${block}" '$1 == block { print $3 }' <<< "${list}" || true)
            update_block "${file}" "${block}" "${image}" "${names[@]}" || failed=1
        done
    done
    return "${failed}"
}
