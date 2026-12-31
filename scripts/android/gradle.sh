# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154,SC2310,SC2312
# SC2034, SC2154: these files share their variables with update.d/70-android.sh.
# SC2310, SC2312: a lookup that finds nothing is an empty version, which each caller handles.
#
# Gradle, its plugins and the version catalog. Part of update.d/70-android.sh.

# ── Gradle change tracking ────────────────────────────────────────────────────
# Every Gradle-side bump (wrapper, settings plugin, catalog entry) is recorded, so that when the build
# fails with all of them applied, verify_build can take them back one at a time to find the one
# responsible - and then walk that one down through its intermediate minor releases.

# -g, as a function reads this file
declare -ga GRADLE_CHANGES=()        # "kind|key|old|new", kind = wrapper | plugin | catalog
declare -gA GRADLE_CHANGE_STEPS=()   # "kind|key" -> fallback versions between old and new, newest first

# Keeps the highest version of each major.minor line from a version list (any order); newest first.
latest_per_minor() {
    sort -V | awk -F. '{ k = $1 "." $2; if (!(k in last)) order[++n] = k; last[k] = $0 }
                       END { for (i = n; i >= 1; i--) print last[order[i]] }'
}

# ${1}=kind ${2}=key ${3}=old ${4}=new, stdin = every candidate version seen for it.
record_gradle_change() {
    local kind="${1}" key="${2}" old="${3}" new="${4}" version steps=""
    while IFS= read -r version; do
        [[ -n "${version}" ]] || continue
        if is_newer "${version}" "${old}" && is_newer "${new}" "${version}"; then
            steps+="${version}"$'\n'
        fi
    done
    GRADLE_CHANGES+=("${kind}|${key}|${old}|${new}")
    GRADLE_CHANGE_STEPS["${kind}|${key}"]=$(latest_per_minor <<< "${steps}" | grep . || true)
}

set_wrapper_version() {
    local version="${1}" dist_type sha256
    dist_type=$(grep -oP '^distributionUrl=.*gradle-[0-9.]+-\K(bin|all)(?=\.zip)' "${GRADLE_WRAPPER_PROPERTIES}") || return 1
    if grep -q '^distributionSha256Sum=' "${GRADLE_WRAPPER_PROPERTIES}"; then
        sha256=$(curl_get "https://services.gradle.org/distributions/gradle-${version}-${dist_type}.zip.sha256" || true)
        if [[ ! "${sha256}" =~ ^[0-9a-f]{64}$ ]]; then
            warn "Could not fetch the sha256 for gradle-${version}-${dist_type}.zip"
            return 1
        fi
        sed -i "s|^distributionSha256Sum=.*|distributionSha256Sum=${sha256}|" "${GRADLE_WRAPPER_PROPERTIES}"
    fi
    sed -i -E "s|gradle-[0-9.]+-(bin\|all)\.zip|gradle-${version}-\\1.zip|" "${GRADLE_WRAPPER_PROPERTIES}"
}

set_settings_plugin_version() {
    local id="${1}" version="${2}"
    sed -i -E "s|(id\(\"${id//./\\.}\"\)[[:space:]]+version[[:space:]]+)\"[^\"]+\"|\\1\"${version}\"|" "${SETTINGS_GRADLE}"
}

set_catalog_version() {
    local ref="${1}" version="${2}"
    sed -i -E "s|^(${ref//./\\.}[[:space:]]*=[[:space:]]*)\"[^\"]*\"|\\1\"${version}\"|" "${VERSION_CATALOG}"
    CATALOG_VERSION["${ref}"]="${version}"
}

set_gradle_version() {
    local kind="${1}" key="${2}" version="${3}"
    case "${kind}" in
        wrapper) set_wrapper_version "${version}" ;;
        plugin)  set_settings_plugin_version "${key}" "${version}" ;;
        catalog) set_catalog_version "${key}" "${version}" && sync_catalog_followers ;;
        *) return 1 ;;
    esac
}

# ── 6. Gradle wrapper ─────────────────────────────────────────────────────────
# Rewrites distributionUrl (and distributionSha256Sum, if one is pinned) to the newest final Gradle
# release, majors included - a Gradle major can remove APIs AGP/KGP or this build script still use,
# and verify_build then steps it back down to the newest Gradle that builds. Only the properties file
# is touched: gradle-wrapper.jar is compatible across versions and is refreshed by `./gradlew wrapper`
# whenever someone chooses to.

update_gradle_wrapper() {
    echo "  ── Fetching latest Gradle version"

    local current
    current=$(grep -oP '^distributionUrl=.*gradle-\K[0-9.]+(?=-(bin|all)\.zip)' "${GRADLE_WRAPPER_PROPERTIES}" || true)
    if [[ -z "${current}" ]]; then
        warn "No distributionUrl in ${GRADLE_WRAPPER_PROPERTIES}, skipping"
        return 0
    fi

    local all_versions latest
    all_versions=$(curl_get "https://services.gradle.org/versions/all" \
        | jq -r '.[] | select(.snapshot == false and .nightly == false and .releaseNightly == false
                         and .rcFor == "" and .milestoneFor == "" and .broken == false) | .version' \
        | stable_only || true)
    latest=$(sort -V <<< "${all_versions}" | tail -1)
    if [[ -z "${latest}" ]]; then
        warn "Could not fetch a stable Gradle version from services.gradle.org, skipping"
        return 0
    fi

    if ! is_newer "${latest}" "${current}"; then
        return 0
    fi

    echo "    gradle: ${current} → ${latest}"
    if ! set_wrapper_version "${latest}"; then
        warn "Skipping the Gradle update"
        return 0
    fi
    # A here-string, not a pipe: a pipe would run record_gradle_change in a subshell and lose the record.
    record_gradle_change wrapper gradle "${current}" "${latest}" <<< "${all_versions}"
}

# ── 7. settings.gradle.kts plugins ────────────────────────────────────────────
# Plugins pinned directly in settings.gradle.kts (`id("…") version "…"`, e.g. the foojay toolchain
# resolver) rather than through the version catalog. Resolved from each plugin's marker artifact,
# majors included (proven by the build, like everything Gradle-side).

update_settings_plugins() {
    echo "  ── Updating plugin versions in ${SETTINGS_GRADLE}"

    local lines=() line
    mapfile -t lines < <(grep -oP 'id\("[^"]+"\)\s+version\s+"[^"]+"' "${SETTINGS_GRADLE}" || true)
    if [[ "${#lines[@]}" -eq 0 ]]; then
        echo "  No versioned plugins found."
        return 0
    fi

    for line in "${lines[@]}"; do
        local id current latest versions
        id=$(grep -oP 'id\("\K[^"]+' <<< "${line}")
        current=$(grep -oP 'version\s+"\K[^"]+' <<< "${line}")
        versions=$(maven_versions "${id}:${id}.gradle.plugin" | stable_only)
        latest=$(sort -V <<< "${versions}" | tail -1)
        if [[ -z "${latest}" ]]; then
            warn "Could not fetch a stable version of plugin '${id}', skipping"
            continue
        fi
        if ! is_newer "${latest}" "${current}"; then
            continue
        fi
        echo "    ${id}: ${current} → ${latest}"
        set_settings_plugin_version "${id}" "${latest}"
        record_gradle_change plugin "${id}" "${current}" "${latest}" <<< "${versions}"
    done
}

# ── 8. Gradle version catalog ─────────────────────────────────────────────────
# Every [versions] entry is bumped to the highest final release (majors included) that fits the
# project: every library sharing the entry, and for a BOM every versionless library the
#     app takes from it, must accept this project's compileSdk and AGP (android_compatible), and a BOM
#     must still manage every one of those versionless libraries (a BOM that drops one - as newer ones
#     may drop material-icons-extended - would leave it with no version at all).
# Candidates are tried newest-first, so the first one that passes is the highest that fits; each one
# rejected along the way is printed with its reason. Whether it then BUILDS is verify_build's call.
#
# The catalog is parsed as it is written here: one-line inline tables with group/name (or module) and
# version.ref for libraries, id and version.ref for plugins. A library with an inline `version = "…"`
# instead of a version.ref is not bumped.
#
# Pinned and paired entries: a `# @update …` comment line among those directly above a [versions] entry
# takes it out of the newest-first walk, because its version is set by something else:
#   # @update hold
#       never changed by this script (say why in the comment beside it).
#   # @update follows <ref>: <group:name> -> <group:name>
#       the version the first artifact, at <ref>'s version, depends on for the second. For a library
#       that another one already brings in and that must stay at the version it brings: declaring it
#       then adds nothing (okio: whatever DataStore uses).
#   # @update matches <ref>: <group:name> -> <group:name>
#       the newest version of the first artifact (this entry's) whose Android build depends on the
#       second at the version <ref> sets for it - managed by <ref> when that is a BOM, otherwise <ref>'s
#       own version. For a JetBrains Multiplatform artifact that wraps an androidx one (Compose UI and
#       the Compose BOM must agree on androidx Compose UI).
# A followed entry moves only with its leader: a leader candidate that leaves a follower with no version
# is rejected like any other that does not fit; followers are set once the leaders are, and again
# whenever verify_build takes a leader back or steps it down; and check_android fails the run if
# one has drifted from its leader anyway (a hand edit, say).

declare -ga CATALOG_REFS=()
declare -gA CATALOG_VERSION=()     # ref -> current version
declare -gA CATALOG_COORDS=()      # ref -> space-separated group:name (plugins as their marker artifact)
declare -gA CATALOG_IS_PLUGIN=()   # ref -> "true" if any user is a plugin
declare -ga CATALOG_UNVERSIONED=() # group:name of libraries with no version (taken from a BOM)
declare -gA CATALOG_RULE=()        # ref -> "hold", "follows" or "matches" (its `# @update` line)
declare -gA CATALOG_LEADER=()      # ref -> the ref it follows or matches
declare -gA CATALOG_RULE_FROM=()   # ref -> the rule's first group:name
declare -gA CATALOG_RULE_TO=()     # ref -> the rule's second group:name
declare -gA CATALOG_INITIAL=()     # ref -> its version before this run, for the summary of followed entries
CATALOG_PARSED=false

parse_version_catalog() {
    [[ "${CATALOG_PARSED}" == "true" ]] && return 0
    CATALOG_PARSED=true
    local section="" line rule=""
    while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${line}" =~ ^[[:space:]]*#[[:space:]]*@update[[:space:]]+(.*[^[:space:]])[[:space:]]*$ ]]; then
            rule="${BASH_REMATCH[1]}"
            continue
        fi
        line="${line%%#*}"
        [[ -z "${line//[[:space:]]/}" ]] && continue
        if [[ "${line}" =~ ^[[:space:]]*\[([a-z-]+)\] ]]; then
            section="${BASH_REMATCH[1]}"
            continue
        fi
        if [[ -n "${rule}" && "${section}" != "versions" ]]; then
            # Only a [versions] entry can be held or followed; a stray rule would otherwise be ignored.
            warn "'# @update ${rule}' is in [${section}] - it belongs above a [versions] entry"
            exit 1
        fi

        local key="" group="" name="" id="" ref=""
        [[ "${line}" =~ ^[[:space:]]*([A-Za-z0-9_.-]+)[[:space:]]*= ]] && key="${BASH_REMATCH[1]}"
        [[ "${line}" =~ version\.ref[[:space:]]*=[[:space:]]*\"([^\"]+)\" ]] && ref="${BASH_REMATCH[1]}"

        case "${section}" in
            versions)
                if [[ "${line}" =~ ^[[:space:]]*([A-Za-z0-9_.-]+)[[:space:]]*=[[:space:]]*\"([^\"]+)\" ]]; then
                    CATALOG_REFS+=("${BASH_REMATCH[1]}")
                    CATALOG_VERSION["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
                    CATALOG_INITIAL["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
                    [[ -n "${rule}" ]] && parse_catalog_rule "${BASH_REMATCH[1]}" "${rule}"
                fi
                rule=""
                ;;
            libraries)
                [[ "${line}" =~ group[[:space:]]*=[[:space:]]*\"([^\"]+)\" ]] && group="${BASH_REMATCH[1]}"
                [[ "${line}" =~ name[[:space:]]*=[[:space:]]*\"([^\"]+)\" ]] && name="${BASH_REMATCH[1]}"
                if [[ "${line}" =~ module[[:space:]]*=[[:space:]]*\"([^\":]+):([^\"]+)\" ]]; then
                    group="${BASH_REMATCH[1]}"
                    name="${BASH_REMATCH[2]}"
                fi
                if [[ -z "${group}" || -z "${name}" ]]; then
                    warn "Could not parse catalog library '${key}', ignoring it"
                    continue
                fi
                if [[ -n "${ref}" ]]; then
                    CATALOG_COORDS["${ref}"]+="${group}:${name} "
                elif [[ ! "${line}" =~ version[[:space:]]*= ]]; then
                    CATALOG_UNVERSIONED+=("${group}:${name}")
                fi
                ;;
            plugins)
                [[ "${line}" =~ id[[:space:]]*=[[:space:]]*\"([^\"]+)\" ]] && id="${BASH_REMATCH[1]}"
                if [[ -n "${id}" && -n "${ref}" ]]; then
                    CATALOG_COORDS["${ref}"]+="${id}:${id}.gradle.plugin "
                    CATALOG_IS_PLUGIN["${ref}"]="true"
                fi
                ;;
            *) ;;
        esac
    done < "${VERSION_CATALOG}"

    local ref leader
    for ref in "${CATALOG_REFS[@]}"; do
        leader="${CATALOG_LEADER[${ref}]:-}"
        [[ -z "${leader}" || -n "${CATALOG_VERSION[${leader}]:-}" ]] && continue
        warn "${ref}: its '# @update' rule names '${leader}', which is not a [versions] entry"
        exit 1
    done
}

# Reads one `# @update …` rule (see above) into CATALOG_RULE and friends. A rule that does not parse
# fails the run: ignoring it would leave its entry free to be bumped past what it is tied to.
parse_catalog_rule() {
    local ref="${1}" rule="${2}"
    local artifact='[A-Za-z0-9_.-]+:[A-Za-z0-9_.-]+'
    if [[ "${rule}" == "hold" ]]; then
        CATALOG_RULE["${ref}"]="hold"
    elif [[ "${rule}" =~ ^(follows|matches)[[:space:]]+([A-Za-z0-9_.-]+):[[:space:]]*(${artifact})[[:space:]]*-\>[[:space:]]*(${artifact})$ ]]; then
        CATALOG_RULE["${ref}"]="${BASH_REMATCH[1]}"
        CATALOG_LEADER["${ref}"]="${BASH_REMATCH[2]}"
        CATALOG_RULE_FROM["${ref}"]="${BASH_REMATCH[3]}"
        CATALOG_RULE_TO["${ref}"]="${BASH_REMATCH[4]}"
    else
        warn "${ref}: cannot read '# @update ${rule}' (expected 'hold', 'follows <ref>: <group:name> -> <group:name>' or 'matches <ref>: <group:name> -> <group:name>')"
        exit 1
    fi
}

# Echoes the version of ${4} (group:name) that ${1}:${2}:${3} depends on; empty if it does not or
# cannot be read. Read from the Gradle module metadata (any variant - a Multiplatform artifact may only
# name it in its common one), following a redirect to an `-android` sibling, which is where a
# JetBrains artifact names the androidx one it wraps; from the POM for an artifact without metadata.
artifact_dependency_version() {
    local group="${1}" name="${2}" version="${3}" target="${4}"
    local module pom found="" target_at
    if module=$(maven_fetch "${group}" "${name}" "${version}" module); then
        found=$(jq -r --arg g "${target%%:*}" --arg n "${target#*:}" '
                    first(.variants[]?.dependencies[]? | select(.group == $g and .module == $n)
                          | .version | (.strictly // .requires // .prefers) // empty) // empty' "${module}" 2>/dev/null) || found=""
        if [[ -z "${found}" ]]; then
            target_at=$(jq -r 'first(.variants[]? | .["available-at"]? // empty
                               | select(.module | endswith("-android"))
                               | "\(.group) \(.module) \(.version)") // empty' "${module}" 2>/dev/null) || target_at=""
            if [[ -n "${target_at}" ]]; then
                local at_group at_name at_version
                read -r at_group at_name at_version <<< "${target_at}"
                found=$(artifact_dependency_version "${at_group}" "${at_name}" "${at_version}" "${target}")
            fi
        fi
    elif pom=$(maven_fetch "${group}" "${name}" "${version}" pom); then
        found=$(awk -v g="${target%%:*}" -v n="${target#*:}" '
            /<dependency>/   { dg = ""; dn = ""; dv = "" }
            /<groupId>/      { v = $0; gsub(/.*<groupId>|<\/groupId>.*/, "", v); dg = v }
            /<artifactId>/   { v = $0; gsub(/.*<artifactId>|<\/artifactId>.*/, "", v); dn = v }
            /<version>/      { v = $0; gsub(/.*<version>|<\/version>.*/, "", v); dv = v }
            /<\/dependency>/ { if (dg == g && dn == n) { print dv; exit } }
        ' "${pom}")
    fi
    echo "${found}"
}

# Echoes the version ${1} (a catalog ref), at version ${2}, sets for ${3} (group:name): what it manages
# for it when one of its artifacts is a BOM, otherwise its own version.
catalog_sets_version() {
    local ref="${1}" version="${2}" target="${3}" coord
    for coord in ${CATALOG_COORDS[${ref}]:-}; do
        if [[ "${coord#*:}" == *bom* ]]; then
            bom_managed_version "${coord%%:*}" "${coord#*:}" "${version}" "${target%%:*}" "${target#*:}"
            return 0
        fi
    done
    echo "${version}"
}

# Echoes the version followed entry ${1} should be at, with its leader at ${2} (default: the leader's
# current version); empty if there is none.
catalog_follower_version() {
    local ref="${1}"
    local leader="${CATALOG_LEADER[${ref}]}"
    local leader_version="${2:-${CATALOG_VERSION[${leader}]:-}}"
    local from="${CATALOG_RULE_FROM[${ref}]}" to="${CATALOG_RULE_TO[${ref}]}"
    [[ -n "${leader_version}" ]] || return 0

    case "${CATALOG_RULE[${ref}]}" in
        follows)
            artifact_dependency_version "${from%%:*}" "${from#*:}" "${leader_version}" "${to}"
            ;;
        matches)
            local wanted candidate wraps
            wanted=$(catalog_sets_version "${leader}" "${leader_version}" "${to}")
            [[ -n "${wanted}" ]] || return 0
            # Newest first. The androidx version a wrapper names only ever rises with the wrapper's, so
            # once one names an older version than wanted, no older wrapper can name it.
            while IFS= read -r candidate; do
                [[ -n "${candidate}" ]] || continue
                wraps=$(artifact_dependency_version "${from%%:*}" "${from#*:}" "${candidate}" "${to}")
                [[ -n "${wraps}" ]] || continue
                if [[ "${wraps}" == "${wanted}" ]]; then
                    echo "${candidate}"
                    return 0
                fi
                is_newer "${wanted}" "${wraps}" && return 0
            done < <(maven_versions "${from}" | stable_only | sort -V -r)
            ;;
        *) ;;
    esac
}

# Returns 0 if every entry following or matching ${1} has a version to go with ${1} at ${2}; otherwise
# prints which one has none and returns 1.
catalog_followers_fit() {
    local leader="${1}" version="${2}" ref
    for ref in "${CATALOG_REFS[@]}"; do
        [[ "${CATALOG_LEADER[${ref}]:-}" == "${leader}" ]] || continue
        if [[ -z "$(catalog_follower_version "${ref}" "${version}")" ]]; then
            echo "no ${ref} goes with it (${CATALOG_RULE[${ref}]} ${leader}: ${CATALOG_RULE_FROM[${ref}]} -> ${CATALOG_RULE_TO[${ref}]})"
            return 1
        fi
    done
    return 0
}

# Sets every followed entry to the version its leader now calls for.
sync_catalog_followers() {
    local ref want
    for ref in "${CATALOG_REFS[@]}"; do
        case "${CATALOG_RULE[${ref}]:-}" in follows|matches) ;; *) continue ;; esac
        want=$(catalog_follower_version "${ref}")
        if [[ -z "${want}" ]]; then
            warn "${ref}: no version found to go with ${CATALOG_LEADER[${ref}]} ${CATALOG_VERSION[${CATALOG_LEADER[${ref}]}]:-}, left at ${CATALOG_VERSION[${ref}]}"
        elif [[ "${want}" != "${CATALOG_VERSION[${ref}]}" ]]; then
            echo "    ${ref}: ${CATALOG_VERSION[${ref}]} → ${want} (${CATALOG_RULE[${ref}]} ${CATALOG_LEADER[${ref}]})"
            set_catalog_version "${ref}" "${want}"
        fi
    done
}

# The AGP version currently in the catalog (as updated so far this run).
catalog_agp_version() {
    local ref
    for ref in "${CATALOG_REFS[@]}"; do
        if [[ " ${CATALOG_COORDS[${ref}]:-}" == *" com.android.application:"* ]]; then
            echo "${CATALOG_VERSION[${ref}]}"
            return 0
        fi
    done
}

# Echoes the version a BOM (bom_group:bom_name:bom_version) manages for group:name; empty if none.
bom_managed_version() {
    local bom_group="${1}" bom_name="${2}" bom_version="${3}" group="${4}" name="${5}"
    local pom
    pom=$(maven_fetch "${bom_group}" "${bom_name}" "${bom_version}" pom) || return 0
    awk -v g="${group}" -v n="${name}" '
        /<dependency>/                  { dg = ""; dn = ""; dv = "" }
        /<groupId>/                     { v = $0; gsub(/.*<groupId>|<\/groupId>.*/, "", v); dg = v }
        /<artifactId>/                  { v = $0; gsub(/.*<artifactId>|<\/artifactId>.*/, "", v); dn = v }
        /<version>/                     { v = $0; gsub(/.*<version>|<\/version>.*/, "", v); dv = v }
        /<\/dependency>/                { if (dg == g && dn == n) { print dv; exit } }
    ' "${pom}"
}

# Returns 0 if every artifact behind ${ref} accepts ${candidate}; otherwise prints why not and returns 1.
catalog_candidate_fits() {
    local ref="${1}" candidate="${2}"
    local coord group name reason

    # Plugins carry no aar-metadata; AGP/Kotlin/KSP compatibility is left to the final build.
    [[ "${CATALOG_IS_PLUGIN[${ref}]:-}" == "true" ]] && return 0

    for coord in ${CATALOG_COORDS[${ref}]}; do
        group="${coord%%:*}"
        name="${coord#*:}"
        if ! reason=$(android_compatible "${group}" "${name}" "${candidate}"); then
            echo "${reason}"
            return 1
        fi

        # A BOM: check what the app actually takes from it - the unversioned libraries its current
        # version manages (another BOM's libraries are that BOM's to vet).
        if [[ "${name}" == *bom* ]]; then
            local managed m_group m_name m_version
            for managed in "${CATALOG_UNVERSIONED[@]}"; do
                m_group="${managed%%:*}"
                m_name="${managed#*:}"
                [[ -n "$(bom_managed_version "${group}" "${name}" "${CATALOG_VERSION[${ref}]}" "${m_group}" "${m_name}")" ]] || continue
                m_version=$(bom_managed_version "${group}" "${name}" "${candidate}" "${m_group}" "${m_name}")
                if [[ -z "${m_version}" ]]; then
                    echo "${group}:${name}:${candidate} no longer manages ${managed}"
                    return 1
                fi
                if ! reason=$(android_compatible "${m_group}" "${m_name}" "${m_version}"); then
                    echo "${reason} (via ${name} ${candidate})"
                    return 1
                fi
            done
        fi
    done

    if ! reason=$(catalog_followers_fit "${ref}" "${candidate}"); then
        echo "${reason}"
        return 1
    fi
    return 0
}

update_version_catalog() {
    echo "  ── Updating the Gradle version catalog (${VERSION_CATALOG})"

    PROJECT_COMPILE_SDK=$(read_compile_sdk)
    if [[ -z "${PROJECT_COMPILE_SDK}" ]]; then
        # Without it no library candidate can be vetted, and an unvetted AndroidX bump is exactly the
        # thing that breaks the build - so skip the catalog rather than guess.
        warn "Could not read compileSdk from ${ANDROID_SDK_PROPERTIES}, skipping the version catalog"
        return 0
    fi

    parse_version_catalog

    local ref
    # CATALOG_REFS is in file order, which puts agp first - so any AGP bump is already in place when
    # the libraries' minAndroidGradlePluginVersion is checked against it.
    for ref in "${CATALOG_REFS[@]}"; do
        local current="${CATALOG_VERSION[${ref}]}"
        local coords="${CATALOG_COORDS[${ref}]:-}"
        case "${CATALOG_RULE[${ref}]:-}" in
            hold)            continue ;;
            follows|matches) continue ;;  # set by sync_catalog_followers, once every leader is
            *) ;;
        esac
        if [[ -z "${coords}" ]]; then
            warn "${ref}: not used by any library or plugin, skipping"
            continue
        fi

        local first_coord="${coords%% *}"
        local all_versions
        all_versions=$(maven_versions "${first_coord}" | stable_only)
        if [[ -z "${all_versions}" ]]; then
            warn "${ref}: could not fetch versions of ${first_coord}, skipping"
            continue
        fi

        local candidate_versions="${all_versions}"

        local candidate chosen="" reason newest_first
        newest_first=$(sort -V -r <<< "${candidate_versions}")
        while IFS= read -r candidate; do
            [[ -n "${candidate}" ]] || continue
            is_newer "${candidate}" "${current}" || break
            if reason=$(catalog_candidate_fits "${ref}" "${candidate}"); then
                chosen="${candidate}"
                break
            fi
            echo "    ${ref} ${candidate} skipped: ${reason}"
        done <<< "${newest_first}"

        if [[ -z "${chosen}" ]]; then
            continue
        fi

        echo "    ${ref}: ${current} → ${chosen}"
        set_catalog_version "${ref}" "${chosen}"
        record_gradle_change catalog "${ref}" "${current}" "${chosen}" <<< "${candidate_versions}"
    done

    # Not recorded as Gradle changes of their own: verify_build takes back and steps down leaders only,
    # and every follower moves with its leader (set_gradle_version).
    sync_catalog_followers
}

# The version a Gradle-side change (see record_gradle_change) currently stands at.
current_gradle_version() {
    local kind="${1}" key="${2}"
    case "${kind}" in
        wrapper) grep -oP '^distributionUrl=.*gradle-\K[0-9.]+(?=-(bin|all)\.zip)' "${GRADLE_WRAPPER_PROPERTIES}" || true ;;
        plugin)  grep -oP "id\\(\"${key//./\\.}\"\\)\\s+version\\s+\"\\K[^\"]+" "${SETTINGS_GRADLE}" || true ;;
        catalog) echo "${CATALOG_VERSION[${key}]:-}" ;;
        *) ;;
    esac
}

# Reports the versions that the build left in place
report_gradle_changes() {
    local change kind key old now
    for change in "${GRADLE_CHANGES[@]}"; do
        IFS='|' read -r kind key old _ <<< "${change}"
        now=$(current_gradle_version "${kind}" "${key}")
        [[ -z "${now}" || "${now}" == "${old}" ]] || report "${key}" "${old}" "${now}"
    done
    # Followed entries move with their leaders, so they are not in GRADLE_CHANGES
    for key in "${CATALOG_REFS[@]}"; do
        case "${CATALOG_RULE[${key}]:-}" in follows|matches) ;; *) continue ;; esac
        [[ "${CATALOG_VERSION[${key}]}" == "${CATALOG_INITIAL[${key}]}" ]] || report "${key}" "${CATALOG_INITIAL[${key}]}" "${CATALOG_VERSION[${key}]}"
    done
}
