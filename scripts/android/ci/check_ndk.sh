#!/bin/bash
# ------------------------------------------------------------------------------
# Script Name:  check_ndk.sh
#
# Description:  Checks that the NDK in gradle/android-sdk.properties can strip the app's native libraries and, if the app asks for them
#               (debugSymbolLevel), extract their symbols. Gradle only warns when it can't, so a normal build passes, and the app is
#               released with libraries that are larger than they should be and without symbols for Google Play's crash reports.
#
#               Run it wherever a new NDK has to be found out: in the workflow that updates the versions, and before a release.
#
# Usage:        code-quality-config/scripts/android/ci/check_ndk.sh [task...]      (from the repository root)
#
#               The tasks are those of the app that use the NDK. By default they are found, whatever variants the app has.
#
# Environment:  ANDROID_APP   (optional) the app's directory (default: app/android)
#
# Requirements: bash, grep, and what the project's build needs
#
# Exit codes:   0 - the NDK works, or the app has nothing for it to do
#               1 - it doesn't
# ------------------------------------------------------------------------------
set -euo pipefail

app="${ANDROID_APP:-app/android}"
project=":${app//\//:}"
symbols="${app}/build/intermediates/native_symbol_tables"
log="$(mktemp)"
trap 'rm -f "${log}"' EXIT

fail() {
    tail -n 40 "${log}" >&2
    echo "❌ ${1}" >&2
    exit 1
}

tasks=("${@}")
if [[ "${#tasks[@]}" -eq 0 ]]; then
    ./gradlew --console=plain "${project}:tasks" --all > "${log}" 2>&1 || fail "Gradle could not list the tasks of ${project}"
    # Their names have the app's variants in them: stripGithubDebugDebugSymbols, or stripDebugDebugSymbols without any
    while IFS= read -r task; do
        [[ -z "${task}" ]] || tasks+=("${project}:${task}")
    done < <(grep -oE '^(strip[A-Za-z0-9]*DebugDebugSymbols|extract[A-Za-z0-9]*ReleaseNativeSymbolTables)\b' "${log}" \
        | grep -vE 'AndroidTest|NonMinified|Benchmark' | sort -u || true)
fi
if [[ "${#tasks[@]}" -eq 0 ]]; then
    echo "✅ The app has no tasks that use the NDK"
    exit 0
fi

# A task that the build has already run would not warn again
arguments=()
for task in "${tasks[@]}"; do
    arguments+=("${task}" --rerun)
done
rm -rf "${symbols}"
./gradlew --console=plain "${arguments[@]}" > "${log}" 2>&1 || fail "The tasks that use the NDK failed"
! grep -qiE 'unable to (strip|extract)' "${log}" || fail "The NDK can't process the app's native libraries"
if grep -qs debugSymbolLevel "${app}/build.gradle.kts" && [[ -z "$(find "${symbols}" -type f -name '*.sym' 2>/dev/null || true)" ]]; then
    fail "The NDK extracted no symbols: there are no files in ${symbols}"
fi
echo "✅ The NDK can process the app's native libraries: ${tasks[*]}"
