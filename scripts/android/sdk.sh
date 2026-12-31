# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154,SC2310,SC2312
# SC2034, SC2154: these files share their variables with update.d/70-android.sh.
# SC2310, SC2312: a lookup that finds nothing is an empty version, which each caller handles.
#
# The Android SDK: compileSdk, the NDK, the command line tools and the emulator. Part of update.d/70-android.sh.

# One value from gradle/android-sdk.properties, or nothing.
sdk_property() {
    grep -oP "^${1}=\K\S+" "${ANDROID_SDK_PROPERTIES}" 2>/dev/null | head -1 || true
}

# Sets one value in gradle/android-sdk.properties.
set_sdk_property() {
    sed -i -E "s|^(${1}=).*|\1${2}|" "${ANDROID_SDK_PROPERTIES}"
}

# Google's SDK repository manifest (the one the SDK installer reads), fetched once per run.
sdk_repository_manifest() {
    local file="${ANDROID_DIR}/repository2-3.xml"
    [[ -s "${file}" ]] || curl_get -o "${file}" "${ANDROID_SDK_REPOSITORY}/repository2-3.xml" 2>/dev/null || return 1
    cat "${file}"
}

# The SDK Gradle builds against: local.properties' sdk.dir when that directory exists (it is often a
# host path that does not exist in the sandbox), else ANDROID_HOME / ANDROID_SDK_ROOT.
android_sdk_dir() {
    local dir=""
    [[ -f ./local.properties ]] && dir=$(grep -oP '^sdk\.dir=\K.*' ./local.properties | head -1 || true)
    [[ -n "${dir}" && -d "${dir}" ]] || dir="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
    [[ -n "${dir}" && -d "${dir}" ]] && echo "${dir}"
    return 0
}

# Installs an SDK package (e.g. "platforms;android-36") into that SDK if it is not already there, via
# sudo when the SDK is not writable (the sandbox's /opt/android-sdk is root-owned). ${2} is the
# directory under the SDK that proves it landed.
install_sdk_package() {
    local package="${1}" check_dir="${2}"
    local sdk android
    sdk=$(android_sdk_dir)
    [[ -n "${sdk}" ]] || { warn "No Android SDK found (local.properties sdk.dir / ANDROID_HOME)"; return 1; }
    [[ -d "${sdk}/${check_dir}" ]] && return 0

    android="${sdk}/cmdline-tools/latest/bin/android"
    [[ -x "${android}" ]] || { warn "No android CLI at ${android}"; return 1; }
    local runner=()
    if [[ ! -w "${sdk}" ]]; then
        sudo -n true 2>/dev/null || { warn "${sdk} is not writable and sudo needs a password"; return 1; }
        runner=(sudo -n)
    fi
    # The exit status is ignored; the directory check below is what decides.
    "${runner[@]}" "${android}" sdk install --sdk="${sdk}" "${package}" </dev/null >/dev/null 2>&1 || true
    [[ -d "${sdk}/${check_dir}" ]]
}

# ── 0. compileSdk (proven by a build) ─────────────────────────────────────────
# compileSdk decides which AndroidX releases the catalog step may take (each declares a minimum), so
# leaving it behind freezes most of the catalog. It is adopted the same way as a JDK major: for each
# newer stable Android platform (newest first), install it, set compileSdk, and build + unit-test the
# project exactly as committed; the first that passes is kept, and written into ai-sandbox-configuration/Dockerfile's
# SDK package install + its check (the workflows pin no platform - .github/scripts/android_sdk_packages.sh
# reads it from gradle/android-sdk.properties at run time). Runs FIRST, before any dependency moves, so a failure is the platform's alone - and so the
# catalog step then vets libraries against the new value.
#
# Minor SDK releases (36.1, 37.2) are platforms in their own right - each its own SDK package, adding
# APIs - so a platform is identified as API.MINOR throughout ("36" is 36.0): compileSdk carries the API
# level and compileSdkMinor the minor (0 for a base release). Only compileSdk has a minor;
# targetSdk and minSdk are whole API levels in AGP's DSL. Package names differ by era - android-36 for
# a base release before API 37, android-37.0 from API 37, android-36.1 / android-37.2 for minors - so
# the name is always taken from the manifest, never built. Canary/preview platforms (which Google also
# lists on the stable channel, with a codename) and the -extN extension-level packages are never taken.
#
# compileSdk only changes the API surface the app is compiled against. targetSdk is NOT moved: it
# opts the app into each release's runtime behaviour changes, which unit tests cannot catch and which
# need testing on a device - that stays a manual decision.

# compileSdk's API level alone (what AndroidX's minCompileSdk is compared with).
read_compile_sdk() {
    sdk_property compileSdk
}

# compileSdk as API.MINOR (compileSdkMinor defaults to 0).
read_compile_sdk_version() {
    local api minor
    api=$(read_compile_sdk)
    [[ -n "${api}" ]] || return 0
    minor=$(sdk_property compileSdkMinor)
    echo "${api}.${minor:-0}"
}

# Echoes "<API.MINOR> <package>" for every stable platform in the SDK manifest, newest first
# (e.g. "37.2 android-37.2", "37.0 android-37.0", "36.1 android-36.1", "36.0 android-36").
stable_android_platforms() {
    local manifest
    manifest=$(sdk_repository_manifest) || return 0
    awk '
        /<remotePackage path="platforms;/ {
            path = $0; sub(/.*path="platforms;/, "", path); sub(/".*/, "", path)
            in_pkg = 1; stable = 0; codename = ""
        }
        in_pkg && /<codename>[^<]+<\/codename>/ { codename = $0 }
        in_pkg && /<channelRef ref="channel-0"\/>/ { stable = 1 }
        in_pkg && /<\/remotePackage>/ {
            in_pkg = 0
            if (stable && codename == "" && path ~ /^android-[0-9]+(\.[0-9]+)?$/) {
                version = path; sub(/^android-/, "", version)
                if (version !~ /\./) version = version ".0"
                print version, path
            }
        }
    ' <<< "${manifest}" | sort -V -r -k1,1 | awk '!seen[$1]++'
}

# Writes API.MINOR into gradle/android-sdk.properties: compileSdk=API and compileSdkMinor=MINOR. Every module
# (build-logic's AndroidSdk) reads them from there, so this one edit moves them all.
set_compile_sdk() {
    set_sdk_property compileSdk "${1%%.*}"
    set_sdk_property compileSdkMinor "${1#*.}"
}

update_compile_sdk() {
    echo "  ── Checking for a newer Android platform (compileSdk)"

    local current
    current=$(read_compile_sdk_version)
    if [[ -z "${current}" ]]; then
        warn "Could not read compileSdk from ${ANDROID_SDK_PROPERTIES}, skipping"
        return 0
    fi

    local candidates=() version package platforms
    platforms=$(stable_android_platforms)
    while read -r version package; do
        [[ -n "${version}" ]] && is_newer "${version}" "${current}" && candidates+=("${version} ${package}")
    done <<< "${platforms}"
    if [[ "${#candidates[@]}" -eq 0 ]]; then
        return 0
    fi
    if [[ "${UPDATE_SKIP_BUILD:-false}" == true ]]; then
        warn "Android ${candidates[0]%% *} is available, but UPDATE_SKIP_BUILD means it cannot be proven - not adopted"
        return 0
    fi

    local candidate backup="${ANDROID_DIR}/android-sdk.properties.orig"
    cp "${ANDROID_SDK_PROPERTIES}" "${backup}"

    for candidate in "${candidates[@]}"; do
        read -r version package <<< "${candidate}"
        echo "  --- compileSdk ${version} (platforms;${package})"
        if ! install_sdk_package "platforms;${package}" "platforms/${package}"; then
            warn "Could not install platforms;${package}, skipping it"
            continue
        fi

        set_compile_sdk "${version}"
        echo "    Building..."
        if run_gradle_build; then
            # The sandbox's platform pin, whatever era its name is from (android-35, android-37.0,
            # android-36.1). The workflows pin none - they ask .github/scripts/android_sdk_packages.sh,
            # which reads gradle/android-sdk.properties.
            sed -i -E "s#platforms([;/])android-[0-9]+(\\.[0-9]+)?([^0-9.a-z-]|$)#platforms\\1${package}\\3#g
                s#^(ARG ANDROID_PLATFORM=)[0-9.]+#\\1${package#android-}#" "${ANDROID_SANDBOX}"
            PROJECT_COMPILE_SDK="${version%%.*}"
            report compileSdk "${current}" "${version}"
            return 0
        fi
        warn "The build fails with compileSdk ${version}:"
        show_build_failure
        cp "${backup}" "${ANDROID_SDK_PROPERTIES}"
    done

    echo "  compileSdk=${current} (no newer platform builds)"
    return 0
}

# ── 0b. NDK (proven by symbol extraction) ─────────────────────────────────────
# The NDK is taken by default: each stable one newer than `ndkVersion` is tried, newest first, majors included, until one passes its proof.
# An app here compiles no native code: the NDK only extracts the symbol tables of the native libraries that AndroidX ships
# (`debugSymbolLevel` in the release build type, which puts them in the App Bundle for Play) and strips those libraries. So the proof is
# exactly that, without a warning. It is written into ai-sandbox-configuration/Dockerfile too (the workflows pin none:
# .github/scripts/android_sdk_packages.sh reads it from gradle/android-sdk.properties). The full build still runs at the end
# (verify_build), as gradle/android-sdk.properties has then changed.
#
# A project overrides this in update.conf: HOLD[ndk]="why" keeps the version it has, and NDK_PROOF_TASKS=(tasks) proves with other tasks.
#
# NDK packages are named by their full version (ndk;30.0.16248370). Betas and release candidates sit on
# a non-stable channel and carry a <preview> revision; neither is ever taken.

read_ndk_version() {
    sdk_property ndkVersion
}

# Echoes every stable NDK version in the SDK manifest, newest first.
stable_ndk_versions() {
    local manifest
    manifest=$(sdk_repository_manifest) || return 0
    awk '
        /<remotePackage path="ndk;[0-9]/ {
            path = $0; sub(/.*path="ndk;/, "", path); sub(/".*/, "", path)
            in_pkg = 1; stable = 0; preview = 0
        }
        in_pkg && /<preview>/ { preview = 1 }
        in_pkg && /<channelRef ref="channel-0"\/>/ { stable = 1 }
        in_pkg && /<\/remotePackage>/ {
            in_pkg = 0
            if (stable && !preview && path ~ /^[0-9]+\.[0-9]+\.[0-9]+$/) print path
        }
    ' <<< "${manifest}" | sort -V -r
}

# The app's tasks that use the NDK, in NDK_PROOF_TASKS, unless update.conf has set them. Their names have the app's variants in them
# (stripGithubDebugDebugSymbols, or stripDebugDebugSymbols without any), so they are asked from Gradle.
find_ndk_proof_tasks() {
    local project=":${ANDROID_APP//\//:}" tasks
    [[ "${#NDK_PROOF_TASKS[@]}" -eq 0 ]] || return 0
    ./gradlew --no-daemon --console=plain "${project}:tasks" --all > "${BUILD_LOG}" 2>&1 || return 1
    tasks=$(grep -oE '^(strip[A-Za-z0-9]*DebugDebugSymbols|extract[A-Za-z0-9]*ReleaseNativeSymbolTables)\b' "${BUILD_LOG}" \
        | grep -vE 'AndroidTest|NonMinified|Benchmark' | sort -u || true)
    [[ -n "${tasks}" ]] || return 0
    mapfile -t NDK_PROOF_TASKS <<< "${tasks}"
    NDK_PROOF_TASKS=("${NDK_PROOF_TASKS[@]/#/"${project}:"}")
}

# Runs the tasks the NDK serves; succeeds only if they pass, warn-free, and wrote symbol files if the app asks for those. (AGP falls
# back to a warning, not a failure, when it cannot use the NDK, so the warning is what gives it away.) Without any such task there is
# nothing to prove, and the full build at the end decides.
prove_ndk() {
    find_ndk_proof_tasks || return 1
    [[ "${#NDK_PROOF_TASKS[@]}" -gt 0 ]] || return 0
    rm -rf "${NDK_SYMBOLS_DIR}"
    ./gradlew --no-daemon --console=plain "${NDK_PROOF_TASKS[@]}" > "${BUILD_LOG}" 2>&1 || return 1
    if grep -qiE 'unable to (strip|extract)' "${BUILD_LOG}"; then
        echo "The NDK tasks warned:" >> "${BUILD_LOG}"
        return 1
    fi
    grep -qs debugSymbolLevel "${ANDROID_APP}/build.gradle.kts" || return 0
    [[ -n "$(find "${NDK_SYMBOLS_DIR}" -type f -name '*.sym' 2>/dev/null)" ]] || {
        echo "No symbol files under ${NDK_SYMBOLS_DIR}" >> "${BUILD_LOG}"
        return 1
    }
}

update_ndk() {
    echo "  ── Checking for a newer Android NDK"

    local current
    current=$(read_ndk_version)
    if [[ -z "${current}" ]]; then
        warn "Could not read ndkVersion from ${ANDROID_SDK_PROPERTIES}, skipping"
        return 0
    fi
    if [[ -v "HOLD[ndk]" ]]; then
        echo "  ndk: held by update.conf: ${HOLD[ndk]}"
        return 0
    fi

    local candidates=() version
    while IFS= read -r version; do
        [[ -n "${version}" ]] && is_newer "${version}" "${current}" && candidates+=("${version}")
    done < <(stable_ndk_versions)
    if [[ "${#candidates[@]}" -eq 0 ]]; then
        return 0
    fi
    if [[ "${UPDATE_SKIP_BUILD:-false}" == true ]]; then
        warn "NDK ${candidates[0]} is available, but UPDATE_SKIP_BUILD means it cannot be proven - not adopted"
        return 0
    fi

    for version in "${candidates[@]}"; do
        echo "  --- NDK ${version}"
        if ! install_sdk_package "ndk;${version}" "ndk/${version}"; then
            warn "Could not install ndk;${version}, skipping it"
            continue
        fi
        set_sdk_property ndkVersion "${version}"
        echo "    Proving it on the native libraries..."
        if prove_ndk; then
            sed -i -E "s#ndk([;/])[0-9]+\\.[0-9]+\\.[0-9]+#ndk\\1${version}#g; s#^(ARG ANDROID_NDK=)[0-9.]+#\\1${version}#" "${ANDROID_SANDBOX}"
            report NDK "${current}" "${version}"
            return 0
        fi
        warn "NDK ${version} failed its proof:"
        show_build_failure
        set_sdk_property ndkVersion "${current}"
    done

    echo "  ndkVersion=${current} (no newer NDK passes its proof)"
    return 0
}

# ── 5. Android cmdline-tools (any Dockerfile that downloads them) ────────────────────────────────
# In a project whose sandbox has ai-sandbox's `android` layer, that is ai-sandbox's own, so there is nothing to do.
#
# The cmdline-tools archive is a direct download verified by sha1, both taken from Google's own SDK
# repository manifest - the same one the SDK installer reads - for the stable-channel `cmdline-tools;latest`
# package's Linux archive. The URL, the checksum and the "(tool revision N.M)" note in the comment
# above them move together or not at all.
#
# The SDK *packages* installed with it (`platforms;android-N`, `build-tools;X.Y.Z`) are NOT bumped here:
# they must match compileSdk and buildToolsVersion in gradle/android-sdk.properties, which move in their own
# sections (or not at all), as does the NDK. check_android checks they still agree.

update_android_tools() {
    local current_url file dockerfiles=()
    for file in "${@}"; do
        ! grep -qE 'commandlinetools-linux-[0-9]+_latest\.zip' "${file}" || dockerfiles+=("${file}")
    done
    [[ "${#dockerfiles[@]}" -gt 0 ]] || return 0
    set_android_paths
    current_url=$(grep -hoP 'commandlinetools-linux-[0-9]+_latest\.zip' "${dockerfiles[@]}" | sort -V | head -1)

    local manifest block
    manifest=$(sdk_repository_manifest || true)
    block=$(awk '/<remotePackage path="cmdline-tools;latest">/ { f = 1 } f { print } f && /<\/remotePackage>/ { exit }' <<< "${manifest}")
    if [[ -z "${block}" ]]; then
        warn "Could not find cmdline-tools;latest in the SDK repository manifest, skipping"
        return 0
    fi
    # channel-0 is "stable"; anything else is beta/dev/canary.
    if ! grep -q '<channelRef ref="channel-0"/>' <<< "${block}"; then
        warn "cmdline-tools;latest is not on the stable channel, skipping"
        return 0
    fi

    local revision archive url sha1
    revision=$(awk -F'[<>]' '/<major>/ { maj = $3 } /<minor>/ { min = $3 } /<\/revision>/ { print maj "." min; exit }' <<< "${block}")
    archive=$(awk -F'[<>]' '
        /<archive>/            { u = ""; c = ""; os = "" }
        /<checksum type="sha1">/ { c = $3 }
        /<url>/                { u = $3 }
        /<host-os>/            { os = $3 }
        /<\/archive>/          { if (os == "linux") { print u, c; exit } }
    ' <<< "${block}")
    read -r url sha1 <<< "${archive}"
    if [[ ! "${url}" =~ ^commandlinetools-linux-[0-9]+_latest\.zip$ || ! "${sha1}" =~ ^[0-9a-f]{40}$ ]]; then
        warn "Unexpected cmdline-tools archive entry (url='${url}', sha1='${sha1}'), skipping"
        return 0
    fi

    if [[ "${current_url}" == "${url}" ]]; then
        return 0
    fi

    if ! curl -fsIL -o /dev/null --connect-timeout 10 --max-time 30 "${ANDROID_SDK_REPOSITORY}/${url}"; then
        warn "${ANDROID_SDK_REPOSITORY}/${url} is not downloadable, skipping"
        return 0
    fi

    report "Android command line tools" "${current_url}" "${url}"
    sed -i -E \
        -e "s|commandlinetools-linux-[0-9]+_latest\.zip|${url}|g" \
        -e "s|echo \"[0-9a-f]{40}  /tmp/cmdline-tools\.zip\"|echo \"${sha1}  /tmp/cmdline-tools.zip\"|" \
        -e "s|\(tool revision [0-9.]+\)|(tool revision ${revision})|" \
        "${dockerfiles[@]}"
}

# The emulator's system image (`system-images;android-N;google_apis;x86_64`, N from the Dockerfile) must
# still be published on the stable channel: if Google withdrew it the image build would fail on the next
# sandbox launch, which is a broken setup and not a stale one, so it fails the run. A NEWER image is only
# reported: sync_emulator_api moves it.
# System images are not in repository2-3.xml (what sdk_repository_manifest reads): each image family has
# its own manifest, and the Google APIs one is below. Prints the version, as the package names it ("34",
# "37.0"), of every stable x86_64 image in it, one a line. Extension builds (android-36-ext19) are left out.
stable_emulator_image_apis() {
    local file="${ANDROID_DIR}/sys-img2-3-google_apis.xml"
    [[ -s "${file}" ]] || curl_get -o "${file}" "${ANDROID_SDK_REPOSITORY}/sys-img/google_apis/sys-img2-3.xml" 2>/dev/null || return 1
    awk '
        /<remotePackage path="system-images;android-[0-9]+(\.[0-9]+)?;google_apis;x86_64">/ { in_pkg = 1; path = $0; stable = 0 }
        in_pkg && /<channelRef ref="channel-0"\/>/ { stable = 1 }
        in_pkg && /<\/remotePackage>/ {
            if (stable) { sub(/.*system-images;android-/, "", path); sub(/;.*/, "", path); print path }
            in_pkg = 0
        }
    ' "${file}"
}

check_emulator_image() {
    local api apis compile_major
    api=$(grep -oP '^ARG EMULATOR_API=\K[0-9.]+' "${ANDROID_SANDBOX}" | head -1 || true)
    [[ -n "${api}" ]] || { warn "No EMULATOR_API in ${ANDROID_SANDBOX}, skipping the emulator image check"; return 0; }
    apis=$(stable_emulator_image_apis) || { warn "Could not fetch Google's system image manifest, skipping the emulator image check"; return 0; }

    if ! grep -qx "${api}" <<< "${apis}"; then
        warn "Emulator image system-images;android-${api};google_apis;x86_64 is no longer a stable image in Google's SDK manifest - run this script, or pick another EMULATOR_API in ${ANDROID_SANDBOX}"
        SYNC_FAILED=1
    fi

    # The emulator follows compileSdk's API level (sync_emulator_api). A platform is often published before
    # its system image, so a missing image is only a warning; an image that exists and is not used is drift.
    compile_major=$(read_compile_sdk)
    if [[ -z "${compile_major}" ]]; then
        return 0
    elif [[ "${api%%.*}" == "${compile_major}" ]]; then
        :  # in sync
    elif [[ -n "$(newest_emulator_image_for "${compile_major}")" ]]; then
        warn "Emulator API DIVERGED from compileSdk: ${ANDROID_SANDBOX} EMULATOR_API=${api}, ${ANDROID_SDK_PROPERTIES} compileSdk=${compile_major}, and android-$(newest_emulator_image_for "${compile_major}") is published - run this script to move it"
        SYNC_FAILED=1
    else
        warn "Emulator API ${api} is behind compileSdk ${compile_major}, but Google has not published a stable Google APIs x86_64 image for API ${compile_major} yet"
    fi
}

# The newest stable image's version for API level ${1} ("37" -> "37.0"), empty when there is none.
newest_emulator_image_for() {
    stable_emulator_image_apis | awk -F. -v major="${1}" '$1 == major' | sort -V | tail -1
}

# ── Emulator: follow compileSdk ──────────────────────────────────────────────
# The sandbox emulator (ai-sandbox-configuration/bin/emulator.sh; baked into ai-sandbox-configuration/Dockerfile) runs the newest Android the
# app compiles against: the newest stable Google APIs image of compileSdk's API level. Google publishes
# an image per API level and for some minor releases (36.1, 37.0) but not for every minor (there is
# none for 37.2), so it matches the LEVEL. Runs after compileSdk has been decided, whether or not that
# moved it, so it also realigns an emulator that has drifted. When the platform exists before its image,
# the emulator stays where it is (the guard at the end warns until the image is published).
sync_emulator_api() {
    echo "  ── Matching the sandbox emulator to compileSdk"

    local compile_major current target
    compile_major=$(read_compile_sdk)
    current=$(grep -oP '^ARG EMULATOR_API=\K[0-9.]+' "${ANDROID_SANDBOX}" | head -1 || true)
    if [[ -z "${compile_major}" || -z "${current}" ]]; then
        warn "Could not read compileSdk or EMULATOR_API, skipping"
        return 0
    fi
    if [[ "${current%%.*}" == "${compile_major}" ]]; then
        # Same level; a newer image of it (37.0 -> 37.1) is still adopted.
        target=$(newest_emulator_image_for "${compile_major}") || target=""
        if [[ -z "${target}" || "${target}" == "${current}" ]]; then
            return 0
        fi
    else
        target=$(newest_emulator_image_for "${compile_major}") || target=""
        if [[ -z "${target}" ]]; then
            warn "No stable Google APIs x86_64 system image for API ${compile_major} yet - the emulator stays on ${current}"
            return 0
        fi
    fi

    sed -i -E "s|^(ARG EMULATOR_API=)[0-9.]+|\\1${target}|" "${ANDROID_SANDBOX}"
    # Not there with ai-sandbox's `android` layer, whose script has no version of its own
    [[ ! -f "${ANDROID_EMULATOR_SCRIPT}" ]] || sed -i -E "s|(EMULATOR_API:-)[0-9.]+|\\1${target}|" "${ANDROID_EMULATOR_SCRIPT}"
    report "sandbox emulator" "android-${current}" "android-${target}"
}
