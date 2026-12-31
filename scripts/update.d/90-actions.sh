# shellcheck shell=bash
# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# shellcheck disable=SC2310
#
# GitHub Actions, each to its latest stable release. One that is pinned to a commit (`@<sha> # v1.2.3`) moves to the commit of that
# release. With ACTIONS_APPLY=false in update.conf, new versions are only reported.

# shellcheck disable=SC2154  # ACTIONS_APPLY is set by update.sh
set -euo pipefail
shopt -s inherit_errexit

add_update actions "GitHub Actions" '.github/workflows/*.yml' '.github/workflows/*.yaml' '.github/actions/*.yml' '.github/actions/*.yaml'

update_actions() {
    local uses use action path_and_action ref current newest sha failed=0
    # `owner/repo[/path]@ref`, and the version in the comment behind a commit
    uses="$(grep -hoP '^\s*(-\s+)?uses:\s+["'\'']?\K[\w.-]+/[\w./-]+@[\w./-]+(["'\'']?\s+#\s*v?[0-9][\w.-]*)?' "${@}" | sort -u || true)"
    while IFS= read -r use; do
        [[ -n "${use}" ]] || continue
        path_and_action="${use%%@*}"
        action="$(cut -d / -f 1,2 <<< "${path_and_action}")"
        ref="$(sed -E 's/^[^@]+@([A-Za-z0-9._\/-]+).*/\1/' <<< "${use}")"
        current="${ref}"
        if [[ "${ref}" =~ ^[0-9a-f]{40}$ ]]; then
            current="$(sed -nE 's/.*#\s*(v?[0-9][A-Za-z0-9._-]*)$/\1/p' <<< "${use}")"
            if [[ -z "${current}" ]]; then
                warn "${action}: pinned to a commit with no version behind it (# v1.2.3), skipping"
                continue
            fi
        elif [[ ! "${ref}" =~ ^v?[0-9] ]]; then
            echo "  ${path_and_action}: follows '${ref}', skipping"
            continue
        fi
        if [[ -v "HOLD[${action}]" ]]; then
            echo "  ${action}: held by update.conf: ${HOLD[${action}]}"
            continue
        fi
        if ! newest="$(latest_release "${action}")"; then
            warn "${action}: no stable release found"
            failed=1
            continue
        fi
        if ! is_newer "${newest#v}" "${current#v}"; then
            report "${path_and_action}" "${current}" "${current}"
            continue
        fi
        if [[ "${ACTIONS_APPLY}" == false ]]; then
            note "${path_and_action}: ${current} → ${newest}"
            continue
        fi
        if [[ "${ref}" == "${current}" ]]; then
            replace_text "${path_and_action}@${ref}" "${path_and_action}@${newest}" "${@}"
        else
            sha="$(github_get "repos/${action}/commits/${newest}" | jq -r '.sha // empty')" || sha=""
            if [[ ! "${sha}" =~ ^[0-9a-f]{40}$ ]]; then
                warn "${action}: the commit of ${newest} was not found"
                failed=1
                continue
            fi
            OLD="${path_and_action}@${ref}" NEW="${path_and_action}@${sha}" TAG="${newest}" \
                perl -pi -e 's/\Q$ENV{OLD}\E(["\x27]?\s+#\s*)v?[0-9][\w.-]*/$ENV{NEW}$1$ENV{TAG}/g' -- "${@}"
        fi
        report "${path_and_action}" "${current}" "${newest}"
    done <<< "${uses}"
    return "${failed}"
}
