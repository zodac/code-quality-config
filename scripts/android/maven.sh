# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154,SC2310,SC2312
# SC2034, SC2154: these files share their variables with update.d/70-android.sh.
# SC2310, SC2312: a lookup that finds nothing is an empty version, which each caller handles.
#
# Maven repositories, and whether a library can be used by the project. Part of update.d/70-android.sh.

# Echoes every published version of group:name (one per line, unordered), merged across all three
# repositories. Merged rather than first-found: a repository can hold a stale copy of another's
# artifact - Google's Maven has the KSP plugin marker frozen at its 2021 state (newest 1.5.30-1.0.0),
# so reading only the first repository that knew KSP silently reported it as up to date.
maven_versions() {
    local group="${1%%:*}" name="${1#*:}"
    local path="${group//.//}/${name}/maven-metadata.xml"
    local repo metadata
    for repo in "${GOOGLE_MAVEN}" "${MAVEN_CENTRAL}" "${GRADLE_PLUGIN_PORTAL}"; do
        if metadata=$(curl_get "${repo}/${path}" 2>/dev/null) && [[ -n "${metadata}" ]]; then
            grep -oP '(?<=<version>)[^<]+' <<< "${metadata}" || true
        fi
    done | sort -u
}

# Downloads group:name:version's .<ext> into the run's cache and echoes its path; returns 1 if no
# repository has it. A miss is remembered too, so a missing .aar is only ever asked for once.
maven_fetch() {
    local group="${1}" name="${2}" version="${3}" ext="${4}"
    local rel="${group//.//}/${name}/${version}/${name}-${version}.${ext}"
    local file="${ANDROID_DIR}/m2/${rel}"

    [[ -f "${file}" ]] && { echo "${file}"; return 0; }
    [[ -f "${file}.missing" ]] && return 1

    mkdir -p "$(dirname "${file}")"
    local repo
    for repo in "${GOOGLE_MAVEN}" "${MAVEN_CENTRAL}"; do
        if curl_get -o "${file}" "${repo}/${rel}" 2>/dev/null; then
            echo "${file}"
            return 0
        fi
    done
    rm -f "${file}"
    touch "${file}.missing"
    return 1
}

# Echoes the aar-metadata.properties of group:name:version (empty for a plain jar, or anything
# without one). Kotlin Multiplatform artifacts (lifecycle, room, compose, …) publish no AAR under
# their root name - their Gradle module metadata redirects Android consumers to a `-android`
# sibling (`available-at`), which is where the AAR, and so the metadata, actually lives.
aar_metadata() {
    local group="${1}" name="${2}" version="${3}"
    local aar module target

    if aar=$(maven_fetch "${group}" "${name}" "${version}" aar); then
        unzip -p "${aar}" META-INF/com/android/build/gradle/aar-metadata.properties 2>/dev/null || true
        return 0
    fi

    module=$(maven_fetch "${group}" "${name}" "${version}" module) || return 0
    target=$(jq -r 'first(.variants[]? | .["available-at"]? // empty
                    | select(.module | endswith("-android"))
                    | "\(.group) \(.module) \(.version)") // empty' "${module}" 2>/dev/null) || target=""
    [[ -n "${target}" ]] || return 0

    local t_group t_name t_version
    read -r t_group t_name t_version <<< "${target}"
    if aar=$(maven_fetch "${t_group}" "${t_name}" "${t_version}" aar); then
        unzip -p "${aar}" META-INF/com/android/build/gradle/aar-metadata.properties 2>/dev/null || true
    fi
    return 0
}

# Returns 0 if group:name:version can be consumed by this project (its compileSdk and AGP), 1 with a
# one-line reason on stdout if not.
android_compatible() {
    local group="${1}" name="${2}" version="${3}"
    local metadata min_sdk min_agp
    metadata=$(aar_metadata "${group}" "${name}" "${version}")
    [[ -n "${metadata}" ]] || return 0

    min_sdk=$(grep -oP '^minCompileSdk=\K[0-9]+' <<< "${metadata}" || true)
    min_agp=$(grep -oP '^minAndroidGradlePluginVersion=\K\S+' <<< "${metadata}" || true)

    if [[ -n "${min_sdk}" ]] && (( min_sdk > PROJECT_COMPILE_SDK )); then
        echo "${group}:${name}:${version} needs compileSdk ${min_sdk} (project: ${PROJECT_COMPILE_SDK})"
        return 1
    fi
    local agp
    agp=$(catalog_agp_version)
    if [[ -n "${min_agp}" && -n "${agp}" ]] && is_newer "${min_agp}" "${agp}"; then
        echo "${group}:${name}:${version} needs AGP ${min_agp} (project: ${agp})"
        return 1
    fi
    return 0
}
