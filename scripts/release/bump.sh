#!/bin/bash
# ------------------------------------------------------------------------------
# Script Name:  bump.sh
#
# Description:  Commits the version after a release: the next patch in VERSION and in every pom.xml (as a -SNAPSHOT), and an empty
#               RELEASE_NOTES.md, whose text is in the release now. What is already staged goes into the same commit, such as an example
#               that names the released version. It doesn't push.
#
# Usage:        code-quality-config/scripts/release/bump.sh <released version>     (from the project's root)
#
# Requirements: Maven, in a project with a pom.xml
# ------------------------------------------------------------------------------
set -euo pipefail
shopt -s inherit_errexit

released="${1:?usage: bump.sh <released version>}"
if [[ ! "${released}" =~ ^([0-9]+\.[0-9]+)\.([0-9]+)$ ]]; then
    echo "❌ Not a version such as 1.2.3: '${released}'" >&2
    exit 1
fi
next="${BASH_REMATCH[1]}.$((BASH_REMATCH[2] + 1))"

echo "${next}" > VERSION
git add -- VERSION
if [[ -e RELEASE_NOTES.md ]]; then
    : > RELEASE_NOTES.md
    git add -- RELEASE_NOTES.md
fi
if [[ -e pom.xml ]]; then
    mvn --batch-mode --quiet versions:set -DnewVersion="${next}-SNAPSHOT" -DgenerateBackupPoms=false -DprocessAllModules
    git add -u -- pom.xml ':(glob)**/pom.xml'
fi
git commit --quiet -m "[CI] Prepare next version: ${next}"
echo "✅ The next version is ${next}"
