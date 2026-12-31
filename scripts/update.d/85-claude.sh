# shellcheck shell=bash
# shellcheck disable=SC2310  # a lookup that fails is handled where it is called
#
# The models in .claude/settings.json's `modelSettings` (the effort level of each): their keys are full IDs, so without this the setting stops
# applying when a model is replaced. Each moves to the newest model of its family. Dated IDs (`-20261001`) are never taken for a version.
set -euo pipefail
shopt -s inherit_errexit

add_update claude "Claude models" .claude/settings.json

update_claude() {
    local settings="${1}" keys page key family old new target content failed=0
    keys="$(jq -r '.modelSettings // {} | keys[]' "${settings}")"
    [[ -n "${keys}" ]] || return 0
    page="$(curl_get https://platform.claude.com/docs/en/about-claude/models/overview.md)"
    while IFS= read -r key; do
        if [[ ! "${key}" =~ ^claude-([a-z]+)-([0-9]+(-[0-9]{1,2})?)$ ]]; then
            warn "${key}: not a claude-<family>-<version> ID, skipping"
            continue
        fi
        family="${BASH_REMATCH[1]}"
        old="${BASH_REMATCH[2]//-/.}"
        new="$(grep -oP "claude-${family}-\K[0-9]+(-[0-9]{1,2})?(?![0-9])" <<< "${page}" | tr - . | sort -uV | tail -n 1 || true)"
        if [[ -z "${new}" ]]; then
            warn "${key}: no model of its family found"
            failed=1
            continue
        fi
        target="claude-${family}-${new//./-}"
        if ! is_newer "${new}" "${old}"; then
            report "${key}" "${old}" "${old}"
        elif jq -e --arg new "${target}" '.modelSettings | has($new)' "${settings}" > /dev/null; then
            note "${settings} has both ${key} and ${target}: remove the old one"
        else
            content="$(jq --arg old "${key}" --arg new "${target}" '.modelSettings |= with_entries(if .key == $old then .key = $new else . end)' "${settings}")"
            echo "${content}" > "${settings}"
            report "claude-${family}" "${old}" "${new}"
        fi
    done <<< "${keys}"
    return "${failed}"
}
