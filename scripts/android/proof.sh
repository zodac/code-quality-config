# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154,SC2310,SC2312
# SC2034, SC2154: these files share their variables with update.d/70-android.sh.
# SC2310, SC2312: a lookup that finds nothing is an empty version, which each caller handles.
#
# Proves the new versions with a build, and takes back those that break it. Part of update.d/70-android.sh.

# ── Gradle build helpers ──────────────────────────────────────────────────────
# One build = the release workflow's own gates. The output goes to a log
# rather than the terminal - a run can build a dozen times - and only the failure is shown.

# ANDROID_BUILD (update.conf) should be what CI requires, with the release builds: only those are shrunk by R8. Which JDK it runs and
# compiles on is up to the Gradle toolchain (gradle/gradle-daemon-jvm.properties). Extra Gradle arguments may be passed.
run_gradle_build() {
    ./gradlew --no-daemon --console=plain "${@}" "${ANDROID_BUILD[@]}" > "${BUILD_LOG}" 2>&1
}

# Prints the "What went wrong" part of the last build's output (or its tail, if there is none).
show_build_failure() {
    local what line
    what=$(awk '/^\* What went wrong/ { f = 1 } /^\* Try:/ { f = 0 } f' "${BUILD_LOG}" | head -25 || true)
    [[ -n "${what}" ]] || what=$(tail -25 "${BUILD_LOG}" || true)
    while IFS= read -r line; do
        echo "       ${line}" >&2
    done <<< "${what}"
}

# ── 12. Build verification ────────────────────────────────────────────────────
# Version metadata can only rule so much out: an AGP/Kotlin/KSP/Gradle combination, or a library's
# own behaviour, can still break the build. So whenever a Gradle input changed, build the debug APK
# and run the unit tests - the same gate the release workflow applies before publishing. When that
# fails, the bumps responsible are found, taken back, and stepped down to the newest versions that
# build (see verify_build), so the run still ends on a building tree with everything else updated.

gradle_inputs_hash() {
    cat "${GRADLE_INPUTS[@]}" 2>/dev/null | sha256sum | cut -d' ' -f1
}

BUILD_FAILED=0

verify_build() {
    local before="${1}"
    echo "  ── Verifying the build"

    local after
    after=$(gradle_inputs_hash)
    if [[ "${after}" == "${before}" ]]; then
        echo "  No Gradle inputs changed; nothing to verify."
        return 0
    fi
    if [[ "${UPDATE_SKIP_BUILD:-false}" == true ]]; then
        warn "Gradle inputs changed but UPDATE_SKIP_BUILD was given - run './gradlew ${ANDROID_BUILD[*]}' before committing"
        return 0
    fi

    echo "  Building with every update applied..."
    if run_gradle_build; then
        echo "The build gates pass with the updated versions"
        return 0
    fi
    warn "The build fails with every update applied:"
    show_build_failure

    # Find the bumps responsible - there can be more than one (say, two majors that each break it):
    #   1. take bumps back one at a time, cumulatively, until the build passes: the last one taken back
    #      is a culprit;
    #   2. re-apply each of the others taken back before it - one that still builds was innocent and
    #      stays, one that breaks it again is another culprit and goes back;
    #   3. step each culprit down through its intermediate minor lines (majors included), keeping the
    #      newest that builds.
    # Each build runs on the tree exactly as it then stands, so the state this ends in is itself proven.
    local change kind key old new passed=false
    local -a reverted=() culprits=()
    echo "  Taking bumps back one at a time until it builds..."
    for change in "${GRADLE_CHANGES[@]}"; do
        IFS='|' read -r kind key old new <<< "${change}"
        set_gradle_version "${kind}" "${key}" "${old}" || continue
        reverted+=("${change}")
        echo "    without ${key} ${new} (back on ${old})..."
        if run_gradle_build; then
            passed=true
            break
        fi
    done
    if [[ "${passed}" != "true" ]]; then
        # Every bump is now back where it started, so what fails is not this run's doing.
        warn "The build fails even with every Gradle bump taken back - not caused by this run's updates:"
        show_build_failure
        BUILD_FAILED=1
        return 0
    fi

    culprits+=("${reverted[-1]}")
    unset 'reverted[-1]'
    for change in "${reverted[@]}"; do
        IFS='|' read -r kind key old new <<< "${change}"
        set_gradle_version "${kind}" "${key}" "${new}" || continue
        echo "    re-applying ${key} ${new}..."
        if ! run_gradle_build; then
            set_gradle_version "${kind}" "${key}" "${old}"
            culprits+=("${change}")
        fi
    done

    for change in "${culprits[@]}"; do
        IFS='|' read -r kind key old new <<< "${change}"
        warn "${key} ${new} breaks the build - looking for the newest version that does not"
        local step chosen="${old}" reason
        while IFS= read -r step; do
            [[ -n "${step}" ]] || continue
            if [[ "${kind}" == "catalog" ]] && ! reason=$(catalog_candidate_fits "${key}" "${step}"); then
                continue
            fi
            set_gradle_version "${kind}" "${key}" "${step}" || continue
            echo "    trying ${key} ${step}..."
            if run_gradle_build; then
                chosen="${step}"
                break
            fi
        done <<< "${GRADLE_CHANGE_STEPS[${kind}|${key}]:-}"
        set_gradle_version "${kind}" "${key}" "${chosen}"
        if [[ "${chosen}" == "${old}" ]]; then
            warn "${key} held at ${old} - every newer version breaks the build (${new} is the newest)"
            note "${key}: ${new} breaks the build, as does every other newer version (now ${old})"
        else
            warn "${key} ${old} → ${chosen} instead: the newest that builds (${new} breaks it)"
        fi
    done
    echo "The build gates pass with the remaining updates"
}

# ── The JDK ───────────────────────────────────────────────────────────────────
# One Java version, owned by the Gradle toolchain (toolchainVersion in gradle/gradle-daemon-jvm.properties). The sandbox's image
# follows it: 20-images.sh moves that within its major. Only a newer LTS is tried, as the others reach their end of life in six months.

read_toolchain_version() {
    grep -oP '^toolchainVersion=\K[0-9]+' "${GRADLE_DAEMON_JVM_PROPERTIES}" 2>/dev/null | head -1 || true
}

# "<major> <image tag>" of each newer LTS that has an image, newest first
JDK_MAJOR_CANDIDATES=()
list_jdk_candidates() {
    local major lts tags tag releases
    major=$(read_toolchain_version)
    [[ -n "${major}" ]] || return 0
    releases=$(curl_get https://api.adoptium.net/v3/info/available_releases | jq -r '.available_lts_releases[]?' | sort -rn || true)
    tags=""
    while IFS= read -r lts; do
        if [[ -z "${lts}" ]] || (( lts <= major )); then continue; fi
        [[ -n "${tags}" ]] || tags=$(image_tags eclipse-temurin) || return 0
        tag=$(grep -E "^${lts}(\.[0-9]+)*_[0-9]+-jdk$" <<< "${tags}" | highest_version || true)
        [[ -z "${tag}" ]] || JDK_MAJOR_CANDIDATES+=("${lts} ${tag}")
    done <<< "${releases}"
}

# For each newer LTS (newest first): point the
# Gradle toolchain at it (`./gradlew updateDaemonJvm`, which also refreshes the per-platform download
# URLs) and build + unit-test from scratch (--rerun-tasks --no-build-cache, so nothing compiled on the
# old JDK is reused) - Gradle fetches the new JDK itself, and the app is then compiled for it too. The
# first major that passes is kept and written everywhere else the major lives; a failing one has the
# toolchain file put back. Runs last, on the fully updated tree, so what is proven is exactly what gets
# committed - and only when that tree already builds on the current JDK, so a failure here is the new
# JDK's alone. Never attempted under UPDATE_SKIP_BUILD.

# Points the Gradle toolchain at JDK <major>, keeping its vendor.
set_toolchain_version() {
    local major="${1}" vendor
    vendor=$(grep -oP '^toolchainVendor=\K\S+' "${GRADLE_DAEMON_JVM_PROPERTIES}" | head -1 || true)
    ./gradlew --no-daemon --console=plain -q updateDaemonJvm --jvm-version="${major}" \
        ${vendor:+--jvm-vendor="${vendor}"} > "${BUILD_LOG}" 2>&1
}

# Writes JDK <major> (sandbox tag <tag>) into the sandbox, the one place outside the toolchain that pins it.
apply_jdk_major() {
    local new_major="${1}" new_tag="${2}" old_major="${3}"

    sed -i "s|^FROM eclipse-temurin:[^ ]* AS jdk|FROM eclipse-temurin:${new_tag} AS jdk|" "${ANDROID_SANDBOX}"
    # The stage-comment and section-heading labels ("JDK 21  —", "── JDK 21 / Node …").
    sed -i -E \
        -e "s|^(#[[:space:]]+JDK )${old_major}( +—)|\\1${new_major}\\2|" \
        -e "s|^(# ── JDK )${old_major}( /)|\\1${new_major}\\2|" \
        "${ANDROID_SANDBOX}"

    # The workflows pin no JDK: their setup-java reads the toolchain's version at run time.
}

try_jdk_major_upgrade() {
    list_jdk_candidates
    [[ "${#JDK_MAJOR_CANDIDATES[@]}" -gt 0 ]] || return 0

    echo "  ── Trying newer JDK majors (adopted only if the build passes on them)"

    if [[ "${UPDATE_SKIP_BUILD:-false}" == true ]]; then
        warn "UPDATE_SKIP_BUILD given: no newer JDK can be proven, so none is adopted"
        return 0
    fi
    if [[ "${BUILD_FAILED}" -ne 0 ]]; then
        warn "The build already fails on the current JDK, so a newer one cannot be judged - not tried"
        return 0
    fi

    local old_major
    old_major=$(read_toolchain_version)
    [[ -n "${old_major}" ]] || { warn "No toolchainVersion in ${GRADLE_DAEMON_JVM_PROPERTIES}, skipping"; return 0; }

    local candidate new_major new_tag backup="${ANDROID_DIR}/gradle-daemon-jvm.properties.orig"
    cp "${GRADLE_DAEMON_JVM_PROPERTIES}" "${backup}"
    for candidate in "${JDK_MAJOR_CANDIDATES[@]}"; do
        read -r new_major new_tag <<< "${candidate}"
        (( new_major > old_major )) || continue
        echo "  --- JDK ${new_major}"

        if ! set_toolchain_version "${new_major}"; then
            warn "Could not point the toolchain at JDK ${new_major}, skipping it:"
            show_build_failure
            cp "${backup}" "${GRADLE_DAEMON_JVM_PROPERTIES}"
            continue
        fi
        echo "    Building on the JDK ${new_major} toolchain (Gradle fetches it if needed)..."
        if run_gradle_build --rerun-tasks --no-build-cache; then
            apply_jdk_major "${new_major}" "${new_tag}" "${old_major}"
            report "JDK (Gradle toolchain and sandbox)" "${old_major}" "${new_major}"
            return 0
        fi
        warn "The build fails on JDK ${new_major} - staying on JDK ${old_major}:"
        show_build_failure
        cp "${backup}" "${GRADLE_DAEMON_JVM_PROPERTIES}"
    done
    return 0
}
