# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154,SC2310,SC2312
# SC2034, SC2154: these files share their variables with update.d/70-android.sh.
# SC2310, SC2312: a lookup that finds nothing is an empty version, which each caller handles.
#
# The JDK. Part of update.d/70-android.sh.
#
# One Java version, owned by the Gradle toolchain (toolchainVersion in gradle/gradle-daemon-jvm.properties). The sandbox's image
# follows it: 20-images.sh moves that within its major. Only a newer LTS is used, as the others reach their end of life in six months.
# The workflows pin no JDK: their setup-java reads the toolchain's version at run time.

read_toolchain_version() {
    grep -oP '^toolchainVersion=\K[0-9]+' "${GRADLE_DAEMON_JVM_PROPERTIES}" 2>/dev/null | head -1 || true
}

# "<major> <image tag>" of the newest LTS that has an image, if it is newer than the major given
newer_jdk() {
    local major="${1}" lts tags="" tag releases
    releases=$(curl_get https://api.adoptium.net/v3/info/available_releases | jq -r '.available_lts_releases[]?' | sort -rn || true)
    while IFS= read -r lts; do
        if [[ -z "${lts}" ]] || (( lts <= major )); then continue; fi
        [[ -n "${tags}" ]] || tags=$(image_tags eclipse-temurin) || return 0
        tag=$(grep -E "^${lts}(\.[0-9]+)*_[0-9]+-jdk$" <<< "${tags}" | highest_version || true)
        if [[ -n "${tag}" ]]; then
            echo "${lts} ${tag}"
            return 0
        fi
    done <<< "${releases}"
}

# Points the Gradle toolchain at JDK <major>, keeping its vendor. Gradle does it, as the file has a download address for every platform.
set_toolchain_version() {
    local major="${1}" vendor log="${ANDROID_DIR}/toolchain.log"
    vendor=$(grep -oP '^toolchainVendor=\K\S+' "${GRADLE_DAEMON_JVM_PROPERTIES}" | head -1 || true)
    ./gradlew --no-daemon --console=plain -q updateDaemonJvm --jvm-version="${major}" \
        ${vendor:+--jvm-vendor="${vendor}"} > "${log}" 2>&1 || {
        tail -25 "${log}" >&2
        return 1
    }
}

update_jdk() {
    echo "  ── Checking for a newer JDK"
    ! is_held java || return 0

    local current new tag
    current=$(read_toolchain_version)
    [[ -n "${current}" ]] || { warn "No toolchainVersion in ${GRADLE_DAEMON_JVM_PROPERTIES}, skipping"; return 0; }
    read -r new tag <<< "$(newer_jdk "${current}")"
    [[ -n "${new}" ]] || return 0
    set_toolchain_version "${new}" || { warn "Gradle could not move the toolchain to JDK ${new}"; return 1; }

    sed -i "s|^FROM eclipse-temurin:[^ ]* AS jdk|FROM eclipse-temurin:${tag} AS jdk|" "${ANDROID_SANDBOX}"
    # The stage-comment and section-heading labels ("JDK 21  —", "── JDK 21 / Node …").
    sed -i -E \
        -e "s|^(#[[:space:]]+JDK )${current}( +—)|\\1${new}\\2|" \
        -e "s|^(# ── JDK )${current}( /)|\\1${new}\\2|" \
        "${ANDROID_SANDBOX}"
    report "JDK (Gradle toolchain and sandbox)" "${current}" "${new}"
}
