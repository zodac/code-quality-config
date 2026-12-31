#!/bin/bash
# ------------------------------------------------------------------------------
# Script Name:  commit-msg.sh
#
# Description:  Git's commit-msg hook: the first line of a commit's message must be "[Category] Short description", as a release's notes
#               are grouped by that category (scripts/release/notes.sh). What follows is free.
#
#               Messages that git writes itself pass: merges, reverts, and the fixup!, squash! and amend! of an autosquash rebase.
#
# Usage:        A project's own hook calls it: exec code-quality-config/scripts/hooks/commit-msg.sh "${1}"
# ------------------------------------------------------------------------------
set -euo pipefail
shopt -s inherit_errexit

# The first line that isn't empty or a comment of git's
subject="$(sed -E '/^(#|[[:space:]]*$)/d' "${1:?usage: commit-msg.sh <message file>}")"
subject="${subject%%$'\n'*}"
case "${subject}" in
    "Merge "* | "Revert \""* | "fixup! "* | "squash! "* | "amend! "*) exit 0 ;;
    *) ;;
esac

# A category without brackets in it, or a space at either end, then one space and the description
if [[ "${subject}" =~ ^\[[^][[:space:]]([^][]*[^][[:space:]])?\]\ [^[:space:]] ]]; then
    exit 0
fi
cat >&2 << MESSAGE
Commit rejected: the first line must be "[Category] Short description".

  Got:      ${subject:-<empty message>}
  Example:  [Docs] Explain how to restore a backup

(git commit --no-verify skips this check once.)
MESSAGE
exit 1
