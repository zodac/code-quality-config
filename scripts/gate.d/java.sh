# shellcheck shell=bash
# The lints and tests of a Maven project, as parent-pom sets them up, in the versions of Java and Maven that pom.xml asks for.

add_step java "Lints and tests of the Maven project" pom.xml
also_runs_for java '*/pom.xml' '*src/*'
# The project's own version, which every release moves: indented once, unlike the versions of anything else
ignores_lines java '^(    |\t)<version>[^<]*</version>[[:space:]]*$'

step_java() {
    local java maven
    local -a DOCKER_ARGS=()
    java="$(grep -oP '<java-release>\K[0-9]+' pom.xml | head -n 1 || true)"
    maven="$(grep -oP '<maven-release>\K[0-9.]+' pom.xml | head -n 1 || true)"
    if [[ -z "${java}" || -z "${maven}" ]]; then
        echo "pom.xml has no <java-release> and <maven-release>" >&2
        return 1
    fi
    # The user's own Maven directory, as builds outside the gate share its downloads. The project is writable, for target/
    mkdir -p "${HOME}/.m2"
    # PMD warns that the JDK it runs on may not be the one that the project is for, as maven-pmd-plugin has no setting to name that. Here it always
    # is, as the image comes from <java-release>. Only this variable turns the warning off
    # shellcheck disable=SC2034,SC2154  # used by run_image, set by gate.sh
    DOCKER_ARGS=(-u "${HOST_USER}" -e MAVEN_CONFIG=/var/maven/.m2 -e PMD_JAVA_DISABLE_AUX_CLASSPATH_WARNINGS=true
        -v "${HOME}/.m2:/var/maven/.m2" -v "${REPO_ROOT}:/app" -w /app)
    # shellcheck disable=SC2154  # set by gate.sh
    run_image "maven:${maven}-eclipse-temurin-${java}" mvn --batch-mode --no-transfer-progress -Duser.home=/var/maven "${MAVEN_GOALS[@]}"
}
