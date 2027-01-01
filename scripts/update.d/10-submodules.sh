# shellcheck shell=bash
# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# shellcheck disable=SC2310
#
# Git submodules, each to its highest X.Y.Z tag. Always first (see update.sh). One that is held isn't fetched either, so a private one can be
# held where there is no access to it.

set -euo pipefail
shopt -s inherit_errexit

add_update submodules "Git submodules" .gitmodules

# ai-sandbox moves itself, with its own command: that also adds the settings and run configurations of the new release, which
# checking out the tag would leave out. A version that is too old to have the command would start a sandbox instead.
move_submodule() {
    local path="${1}" tag="${2}"
    if [[ -f "${path}/sandbox.sh" && -d "${path}/image/base" ]]; then
        if ! grep -q '^update()' "${path}/sandbox.sh"; then
            warn "${path} is too old to update itself: move it to 1.1.0 or newer by hand"
            return 1
        fi
        "${path}/sandbox.sh" update "${tag}" >&2
    else
        git -C "${path}" -c advice.detachedHead=false checkout --quiet "refs/tags/${tag}"
    fi
}

update_submodules() {
    local paths path current newest tags failed=0
    paths="$(git config --file .gitmodules --get-regexp '\.path$' | cut -d ' ' -f 2-)"
    while IFS= read -r path; do
        if [[ -v "HOLD[${path}]" ]]; then
            echo "  ${path}: held by update.conf: ${HOLD[${path}]}"
            continue
        fi
        if [[ ! -e "${path}/.git" ]]; then
            warn "${path} is not checked out (git submodule update --init), skipping"
            continue
        fi
        # Inside a sandbox, ai-sandbox can only be read: the host or the CI has to move it
        if [[ ! -w "${path}" ]]; then
            warn "${path} is read-only here, skipping"
            continue
        fi
        if ! git -C "${path}" fetch --quiet --tags origin \
            || ! current="$(git -C "${path}" describe --tags --always)" \
            || ! tags="$(git -C "${path}" tag --list)"; then
            warn "${path} could not be fetched"
            failed=1
            continue
        fi
        newest="$(grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' <<< "${tags}" | highest_version || true)"
        if [[ -z "${newest}" ]]; then
            warn "${path} has no X.Y.Z tags, skipping"
            continue
        fi
        if [[ "${current}" != "${newest}" ]] && git -C "${path}" merge-base --is-ancestor "refs/tags/${newest}" HEAD; then
            echo "  ${path}: ${current} (ahead of its newest release, ${newest})"
            continue
        fi
        if [[ "${current}" != "${newest}" ]] && ! move_submodule "${path}" "${newest}"; then
            warn "${path} could not be moved to ${newest}"
            failed=1
            continue
        fi
        report "${path}" "${current}" "${newest}"
    done <<< "${paths}"
    return "${failed}"
}
