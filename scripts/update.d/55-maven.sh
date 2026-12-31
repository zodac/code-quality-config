# shellcheck shell=bash
#
# Maven dependencies and plugins whose versions are properties in pom.xml. In Maven's own image, so nothing has to be installed. After
# 25-java.sh, as it runs in the versions of Java and Maven that the project has by then.
set -euo pipefail
shopt -s inherit_errexit

add_update maven "Maven dependencies" pom.xml

# As in is_prerelease (lib/registry.sh)
MAVEN_PRERELEASES='(?i).*[-._](alpha|beta|rc|cr|m|snapshot|milestone|preview|pre|ea|nightly|dev)[-._]?[0-9]*([-._].*)?'

update_maven() {
    local pom="${1}" java maven cache before changes name old new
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
