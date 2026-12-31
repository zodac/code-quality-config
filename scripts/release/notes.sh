#!/bin/bash
# ------------------------------------------------------------------------------
# Script Name:  notes.sh
#
# Description:  Writes the text of a GitHub release: RELEASE_NOTES.md if the project has one with anything in it, the Docker image,
#               and every commit since the previous release, grouped by its category ("[Category] text").
#
#               A commit is listed by its subject, and also by each line of its body that has a category of its own. One without a
#               category is under "Uncategorised", and the release's own "Prepare next version" is left out.
#
# Usage:        code-quality-config/scripts/release/notes.sh [--image <image:version>] [previous tag]     (from the project's root)
#
#               The previous tag is the newest X.Y.Z one before this commit by default, so run this before tagging the release. Without
#               one, all commits are listed. In a workflow the text is the step's output `body`; it is always printed too.
#
# Requirements: git, with the full history and tags (fetch-depth: 0)
#
# Environment:  CHANGELOG_FIRST   Categories to list first, separated by commas (in any case): "AI,CI"
#               CHANGELOG_REST    The heading of the others, if CHANGELOG_FIRST is set: "Trackers"
# ------------------------------------------------------------------------------
set -euo pipefail
shopt -s inherit_errexit

image=""
if [[ "${1:-}" == "--image" ]]; then
    image="${2:?--image needs the image and its version}"
    shift 2
fi
# --match: a tag that isn't a version, such as one that hosts images, isn't a release
previous="${1:-$(git describe --tags --abbrev=0 --match='[0-9]*.[0-9]*.[0-9]*' 2> /dev/null || true)}"
repository="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}"

declare -A entries=()
add_entry() { # hash, line
    local category="Uncategorised" text="${2}"
    # Any category that the commit hooks allow, with spaces and slashes too
    if [[ "${2}" =~ ^\[([^]]+)\]\ +(.+)$ ]]; then
        category="${BASH_REMATCH[1]}"
        text="${BASH_REMATCH[2]}"
    fi
    [[ "${text}" != "Prepare next version: "* ]] || return 0
    entries["${category}"]+="- [[${1}](${repository}/commit/${1})] ${text}"$'\n'
}

log="$(git log --format='%x1e%h%x1f%s%x1f%b' "${previous:+${previous}..}HEAD")"
while IFS= read -r -d $'\x1e' commit; do
    [[ -n "${commit}" ]] || continue
    hash="${commit%%$'\x1f'*}"
    commit="${commit#*$'\x1f'}"
    add_entry "${hash}" "${commit%%$'\x1f'*}"
    while IFS= read -r line; do
        if [[ "${line}" =~ ^\[[^]]+\]\ +[^[:space:]] ]]; then add_entry "${hash}" "${line}"; fi
    done <<< "${commit#*$'\x1f'}"
done <<< "${log}"$'\x1e'

changelog() {
    local category first=",${CHANGELOG_FIRST:-}," sorted
    local -a leading=() rest=()
    if [[ "${#entries[@]}" -eq 0 ]]; then
        echo "- No notable changes"
        return 0
    fi
    sorted="$(printf '%s\n' "${!entries[@]}" | LC_ALL=C sort -f)"
    while IFS= read -r category; do
        if [[ "${first,,}" == *",${category,,},"* ]]; then leading+=("${category}"); else rest+=("${category}"); fi
    done <<< "${sorted}"
    for category in "${leading[@]}"; do printf '**[%s]**\n%s\n' "${category}" "${entries[${category}]}"; done
    [[ "${#rest[@]}" -gt 0 ]] || return 0
    [[ -z "${CHANGELOG_FIRST:-}" || -z "${CHANGELOG_REST:-}" ]] || printf '*%s:*\n\n' "${CHANGELOG_REST}"
    for category in "${rest[@]}"; do printf '**[%s]**\n%s\n' "${category}" "${entries[${category}]}"; done
}

body="$(
    if [[ -s RELEASE_NOTES.md ]]; then
        cat RELEASE_NOTES.md
        printf '\n---\n\n'
    fi
    if [[ -n "${image}" ]]; then
        printf 'Docker image pushed to Docker Hub:\n[docker pull %s](https://hub.docker.com/r/%s/tags)\n\n' "${image}" "${image%%:*}"
    fi
    printf '## Changes%s:\n\n' "${previous:+ since ${previous}}"
    changelog
)"
printf '%s\n' "${body}"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    # A delimiter that no text can contain by accident
    end="END_OF_NOTES_${RANDOM}${RANDOM}"
    printf 'body<<%s\n%s\n%s\n' "${end}" "${body}" "${end}" >> "${GITHUB_OUTPUT}"
fi
