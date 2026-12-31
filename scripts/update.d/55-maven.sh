# shellcheck shell=bash
#
# The parent of pom.xml, then the Maven dependencies and plugins whose versions are properties in it. In Maven's own image, so nothing has to be installed. After
# 25-java.sh, as it runs in the versions of Java and Maven that the project has by then.
# shellcheck disable=SC2310  # a lookup that fails is handled where it is called
set -euo pipefail
shopt -s inherit_errexit

add_update maven "Maven dependencies" pom.xml

# As in is_prerelease (lib/registry.sh)
MAVEN_PRERELEASES='(?i).*[-._](alpha|beta|rc|cr|m|snapshot|milestone|preview|pre|ea|nightly|dev)[-._]?[0-9]*([-._].*)?'

# The newest version of the parent on Maven Central, with the same major. First, as it sets the versions of other things
update_parent() {
    local pom="${1}" parent group artifact old new
    parent="$(sed -n '/<parent>/,/<\/parent>/p' "${pom}")"
    group="$(sed -nE 's|.*<groupId>([^<]+)</groupId>.*|\1|p' <<< "${parent}")"
    artifact="$(sed -nE 's|.*<artifactId>([^<]+)</artifactId>.*|\1|p' <<< "${parent}")"
    old="$(sed -nE 's|.*<version>([0-9.]+)</version>.*|\1|p' <<< "${parent}")"
    [[ -n "${group}" && -n "${artifact}" && -n "${old}" ]] || return 0 # no parent, or not a release
    if [[ -v "HOLD[${artifact}]" ]]; then
        echo "  ${artifact}: held by update.conf: ${HOLD[${artifact}]}"
        return 0
    fi
    new="$(curl_get "https://repo1.maven.org/maven2/${group//.//}/${artifact}/maven-metadata.xml" | grep -oP '<version>\K[^<]+' | stable_only)" || return 1
    parent="$(highest_version <<< "${new}")"
    new="$(grep -E "^${old%%.*}\." <<< "${new}" | highest_version || true)"
    [[ -n "${new}" ]] || return 1
    [[ "${parent%%.*}" == "${old%%.*}" ]] || note "${artifact}: new major version ${parent} (now ${new})"
    is_newer "${new}" "${old}" || new="${old}"
    NEW="${new}" perl -0pi -e 's|(<parent>.*?<version>)[^<]+|$1$ENV{NEW}|s' "${pom}"
    report "${artifact}" "${old}" "${new}"
}

update_maven() {
    local pom="${1}" java maven cache before changes name old new
    update_parent "${pom}" || warn "${pom}: the newest version of its parent was not found"
    java="$(grep -oP '<java-release>\K[0-9]+' "${pom}" | head -n 1 || true)"
    maven="$(grep -oP '<maven-release>\K[0-9.]+' "${pom}" | head -n 1 || true)"
    if [[ -z "${java}" || -z "${maven}" ]]; then
        warn "${pom} has no <java-release> and <maven-release>"
        return 1
    fi
    before="$(<"${pom}")"
    cache="$(cache_dir maven)"
    # shellcheck disable=SC2154  # HOST_USER is set by common.sh
    docker run --rm --quiet -u "${HOST_USER}" -e MAVEN_CONFIG=/cache/.m2 -v "${cache}:/cache" \
        -v "${PWD}:/repo" -w /repo "maven:${maven}-eclipse-temurin-${java}" \
        mvn --batch-mode --quiet --no-transfer-progress -Duser.home=/cache -Dmaven.repo.local=/cache/repository \
        versions:update-properties -DgenerateBackupPoms=false "-Dmaven.version.ignore=${MAVEN_PRERELEASES}"
    changes="$(diff <(echo "${before}") "${pom}" || true)"
    while IFS=' ' read -r name new; do
        [[ -n "${name}" ]] || continue
        old="$(grep -oP "^<\s*<\Q${name}\E>\K[^<]+" <<< "${changes}" | head -n 1 || true)"
        report "${name}" "${old:-?}" "${new}"
    done < <(sed -nE 's/^>\s*<([^>]+)>([^<]+)<.*/\1 \2/p' <<< "${changes}" || true)
}
