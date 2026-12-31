# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154,SC2310,SC2312
# SC2034, SC2154: this file shares its variables with scripts/android, and with update.sh.
# SC2310, SC2312: a lookup that finds nothing is an empty version, which each caller handles.
#
# Android projects: compileSdk, the NDK, Gradle, its plugins, the version catalog, the JDK, and the sandbox's Android tools. Whatever the
# build depends on is proven by building the project, and taken back if it breaks that. So this can take from minutes to hours.
#
# It is for projects with this layout:
#   gradle/android-sdk.properties      compileSdk, compileSdkMinor, buildToolsVersion and ndkVersion, read by the build and by CI
#   gradle/gradle-daemon-jvm.properties, gradle/libs.versions.toml, settings.gradle.kts
#   <ANDROID_APP>/build.gradle.kts     the app
#   ai-sandbox-configuration/Dockerfile  as in ai-sandbox's examples/android-gradle, with the versions for its `android` layer:
#                                      ARG ANDROID_PLATFORM, ANDROID_BUILD_TOOLS, ANDROID_NDK and EMULATOR_API. Or, as before that
#                                      layer, one that installs those itself, beside a bin/emulator.sh.
#
# targetSdk, minSdk and buildToolsVersion never move: they change what the app does, or follow AGP.
#
# In update.conf: ANDROID_APP (the app's directory), ANDROID_BUILD (the Gradle tasks that prove a version), HOLD[ndk]="why" (to keep the
# NDK) and NDK_PROOF_TASKS (the tasks that prove a new one, instead of those that are found).
# UPDATE_SKIP_BUILD=true in the environment builds nothing: then a new compileSdk, NDK or JDK is not used, as nothing proves it.
#
# The build needs a JDK to start Gradle with, the Android SDK, and unzip.
set -euo pipefail
shopt -s inherit_errexit

ANDROID_APP="app/android"
ANDROID_BUILD=(assembleDebug testDebugUnitTest lintDebug lintRelease)
NDK_PROOF_TASKS=() # found by find_ndk_proof_tasks

ANDROID_SDK_PROPERTIES="gradle/android-sdk.properties"
GRADLE_DAEMON_JVM_PROPERTIES="gradle/gradle-daemon-jvm.properties"
GRADLE_WRAPPER_PROPERTIES="gradle/wrapper/gradle-wrapper.properties"
VERSION_CATALOG="gradle/libs.versions.toml"
SETTINGS_GRADLE="settings.gradle.kts"
ANDROID_SANDBOX="ai-sandbox-configuration/Dockerfile"
ANDROID_EMULATOR_SCRIPT="ai-sandbox-configuration/bin/emulator.sh"
WORKFLOWS_DIR=".github/workflows"

GOOGLE_MAVEN="https://dl.google.com/android/maven2"
MAVEN_CENTRAL="https://repo1.maven.org/maven2"
GRADLE_PLUGIN_PORTAL="https://plugins.gradle.org/m2"
ANDROID_SDK_REPOSITORY="https://dl.google.com/android/repository"

for android_part in maven sdk gradle proof; do
    # shellcheck source=/dev/null  # each is linted as a file of its own
    source "${SHARED_DIR}/scripts/android/${android_part}.sh"
done
unset android_part

add_update android "Android" "${ANDROID_SDK_PROPERTIES}"
add_check check_android
add_update android-tools "The Android command line tools in the Dockerfiles" '*Dockerfile'

# Not when this file is read, as TEMP_DIR and update.conf come later
set_android_paths() {
    ANDROID_DIR="${TEMP_DIR}/android" # downloads, which are kept until the end of the run, and the build's log
    mkdir -p "${ANDROID_DIR}"
    BUILD_LOG="${ANDROID_DIR}/gradle-build.log"
    NDK_SYMBOLS_DIR="${ANDROID_APP}/build/intermediates/native_symbol_tables"
    # Everything that the build depends on: it is only built again if one of these changed
    GRADLE_INPUTS=("${VERSION_CATALOG}" "${GRADLE_WRAPPER_PROPERTIES}" "${SETTINGS_GRADLE}" "${ANDROID_APP}/build.gradle.kts"
        "${GRADLE_DAEMON_JVM_PROPERTIES}" "${ANDROID_SDK_PROPERTIES}")
}

update_android() {
    local before part file failed=0
    set_android_paths
    for file in "${GRADLE_INPUTS[@]}" "${ANDROID_SANDBOX}"; do
        if [[ ! -f "${file}" ]]; then
            warn "${file} not found: see the layout in code-quality-config/scripts/update.d/70-android.sh"
            return 1
        fi
    done
    before=$(gradle_inputs_hash)
    # compileSdk first, on the project as committed: a failure is then its own, and the libraries are chosen for the new value
    for part in update_compile_sdk sync_emulator_api update_ndk update_gradle_wrapper update_settings_plugins update_version_catalog; do
        "${part}" || {
            warn "${part} failed, continuing"
            failed=1
        }
    done
    verify_build "${before}"
    try_jdk_major_upgrade
    report_gradle_changes
    # For check_android: this is a failure of the whole run, not of this update
    [[ "${BUILD_FAILED}" -eq 0 ]] || touch "${ANDROID_DIR}/build-failed"
    return "${failed}"
}

# ── Values that must agree across files ───────────────────────────────────────
# One that is in more than one place must be the same everywhere, or the setup is broken. The workflows are read too, though they should
# hold none of these: they read them from the Gradle files.

# Reports one group: ${1} = label, remaining args = "<value> <where>" pairs (empty values ignored).
check_group() {
    local label="${1}"
    shift
    local values=() entry
    for entry in "${@}"; do
        [[ -n "${entry%% *}" ]] && values+=("${entry}")
    done
    if [[ "${#values[@]}" -eq 0 ]]; then
        warn "${label}: no pins found to verify"
        return 0
    fi

    local distinct distinct_count
    distinct=$(printf '%s\n' "${values[@]}" | awk '{ print $1 }' | sort -u)
    distinct_count=$(grep -c . <<< "${distinct}" || true)
    if [[ "${distinct_count}" -gt 1 ]]; then
        warn "${label} DIVERGED:"
        printf '       %s\n' "${values[@]}" >&2
        SYNC_FAILED=1
    fi
}

# A subshell, as it sets a lot of variables
check_android() (
    [[ -f "${ANDROID_SDK_PROPERTIES}" ]] || return 0
    echo "🔍 The Android versions that must agree"
    set_android_paths
    SYNC_FAILED=0
    if [[ -f "${ANDROID_DIR}/build-failed" ]]; then
        warn "The Gradle build fails, see the output of the android update"
        SYNC_FAILED=1
    fi

    local entries=() v workflow

    # ── JDK major ──
    entries=()
    v=$(read_toolchain_version)
    entries+=("${v} (${GRADLE_DAEMON_JVM_PROPERTIES} toolchainVersion)")
    v=$(grep -oP '^FROM eclipse-temurin:\K[0-9]+(?=[._])' "${ANDROID_SANDBOX}" | head -1 || true)
    entries+=("${v} (${ANDROID_SANDBOX} jdk stage)")
    for workflow in "${WORKFLOWS_DIR}"/*.yml; do
        while IFS= read -r v; do
            entries+=("${v} (${workflow} java-version)")
        done < <(grep -oP "java-version:\s*['\"]?\K[0-9]+" "${workflow}" || true)
    done
    check_group "JDK major" "${entries[@]}"

    # ── Android platform (as API.MINOR, so 37.0 and 37.2 are told apart) ──
    entries=()
    v=$(read_compile_sdk_version)
    entries+=("${v} (${ANDROID_SDK_PROPERTIES} compileSdk + compileSdkMinor)")
    for f in "${ANDROID_SANDBOX}" "${WORKFLOWS_DIR}"/*.yml; do
        while IFS= read -r v; do
            [[ "${v}" == *.* ]] || v="${v}.0"
            entries+=("${v} (${f})")
        done < <(grep -oP '(platforms[;/]android-|^ARG ANDROID_PLATFORM=)\K[0-9]+(\.[0-9]+)?(?![0-9.a-z-])' "${f}" || true)
    done
    check_group "Android platform" "${entries[@]}"

    # ── Build-tools ──
    entries=()
    v=$(sdk_property buildToolsVersion)
    entries+=("${v} (${ANDROID_SDK_PROPERTIES} buildToolsVersion)")
    for f in "${ANDROID_SANDBOX}" "${WORKFLOWS_DIR}"/*.yml; do
        while IFS= read -r v; do
            entries+=("${v} (${f})")
        done < <(grep -oP '(build-tools[;/]|^ARG ANDROID_BUILD_TOOLS=)\K[0-9][0-9.]*[0-9]' "${f}" || true)
    done
    check_group "Build-tools" "${entries[@]}"

    # ── NDK ──
    entries=()
    v=$(read_ndk_version)
    entries+=("${v} (${ANDROID_SDK_PROPERTIES} ndkVersion)")
    for f in "${ANDROID_SANDBOX}" "${WORKFLOWS_DIR}"/*.yml; do
        while IFS= read -r v; do
            entries+=("${v} (${f})")
        done < <(grep -oP '(ndk[;/]|^ARG ANDROID_NDK=)\K[0-9]+\.[0-9]+\.[0-9]+' "${f}" || true)
    done
    check_group "NDK" "${entries[@]}"

    # ── Emulator API (ai-sandbox-configuration/Dockerfile's choice, and the fallback in ai-sandbox-configuration/bin/emulator.sh) ──
    entries=()
    v=$(grep -oP '^ARG EMULATOR_API=\K[0-9.]+' "${ANDROID_SANDBOX}" | head -1 || true)
    entries+=("${v} (${ANDROID_SANDBOX} ARG EMULATOR_API)")
    v=$(grep -soP 'EMULATOR_API:-\K[0-9.]+' "${ANDROID_EMULATOR_SCRIPT}" | head -1 || true)
    entries+=("${v} (${ANDROID_EMULATOR_SCRIPT} fallback)")
    check_group "Emulator API" "${entries[@]}"

    # ── Followed catalog entries ──
    local ref leader
    parse_version_catalog
    for ref in "${CATALOG_REFS[@]}"; do
        case "${CATALOG_RULE[${ref}]:-}" in follows|matches) ;; *) continue ;; esac
        leader="${CATALOG_LEADER[${ref}]}"
        v=$(catalog_follower_version "${ref}")
        if [[ -z "${v}" ]]; then
            warn "${ref}: could not work out the version ${leader} ${CATALOG_VERSION[${leader}]:-} calls for"
            SYNC_FAILED=1
            continue
        fi
        check_group "${ref} (${CATALOG_RULE[${ref}]} ${leader})" \
            "${CATALOG_VERSION[${ref}]} (${VERSION_CATALOG} ${ref})" \
            "${v} (what ${leader} ${CATALOG_VERSION[${leader}]:-} calls for)"
    done

    check_emulator_image
    return "${SYNC_FAILED}"
)
