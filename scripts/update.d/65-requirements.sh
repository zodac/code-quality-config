# shellcheck shell=bash
# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# shellcheck disable=SC2310
#
# Python packages in requirements.txt files: the lines with `package>=version`. One that is pinned with `==` stays where it is.
set -euo pipefail
shopt -s inherit_errexit

add_update requirements "Python packages" '*requirements.txt'

update_requirements() {
    local file name old new failed=0
    for file in "${@}"; do
        while read -r name old; do
            [[ -n "${name}" ]] || continue
            if ! new="$(curl_get "https://pypi.org/pypi/${name}/json" | jq -r '.info.version // empty')" || [[ -z "${new}" ]] || is_prerelease "${new}"; then
                warn "${name}: no stable version found"
                failed=1
                continue
            fi
            is_newer "${new}" "${old}" || new="${old}"
            sed -i "s|^${name//./\\.}>=${old//./\\.}|${name}>=${new}|" "${file}"
            report "${name}" "${old}" "${new}"
        done < <(sed -nE 's/^([A-Za-z0-9._-]+)>=([0-9A-Za-z._-]+).*/\1 \2/p' "${file}" || true)
    done
    return "${failed}"
}
