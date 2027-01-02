#!/bin/bash
# ------------------------------------------------------------------------------
# Script Name:  run_tests.sh
#
# Description:  Tests gate.sh and update.sh, in scratch projects that have this repository's working tree as their submodule.
#
#               The test_gate_* and test_update_* functions replace `docker` and `curl` with fakes: they are about which steps run,
#               and what is written. The test_linter_* functions run the real linters, each on a good file and on a broken one.
#
#               Every test runs at the same time, in a directory of its own.
#
# Usage:        scripts/tests/run_tests.sh [test...]      (default: every test)
#
# Requirements: bash 5.1+, docker, git, jq, perl
# ------------------------------------------------------------------------------

# SC2310, SC2312: expect_* and the commands under test are meant to fail here. SC1003, SC2016: the text of scripts and Dockerfiles
# shellcheck disable=SC1003,SC2016,SC2310,SC2312
set -euo pipefail
shopt -s inherit_errexit

SOURCE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH}"' EXIT

# The tests make commits and clone from local paths, whatever the user's own git settings are
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_COUNT=4 \
    GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=test GIT_CONFIG_KEY_1=user.email GIT_CONFIG_VALUE_1=test@example.com \
    GIT_CONFIG_KEY_2=protocol.file.allow GIT_CONFIG_VALUE_2=always GIT_CONFIG_KEY_3=init.defaultBranch GIT_CONFIG_VALUE_3=main
unset GITHUB_TOKEN GATE_LOG_DIR UPDATE_SUMMARY_FILE UPDATE_NOTES_FILE UPDATE_RESTARTED

# ── Helpers ───────────────────────────────────────────────────────────────────

fail() {
    echo "FAILED: ${*}" >&2
    [[ ! -f output ]] || sed 's/^/    | /' output >&2
    exit 1
}

# Runs a command, keeping what it prints in the file `output`: the exit code to expect, then the command
expect_exit() {
    local expected="${1}" result=0
    shift
    "${@}" > output 2>&1 || result="${?}"
    [[ "${result}" -eq "${expected}" ]] || fail "exit code ${result} instead of ${expected}: ${*}"
}

expect_output() { grep -qF -- "${1}" output || fail "the output doesn't have '${1}'"; }
expect_no_output() { ! grep -qF -- "${1}" output || fail "the output has '${1}'"; }
expect_line() { grep -qxF -- "${2}" "${1}" || fail "${1} doesn't have the line '${2}':" "$(cat "${1}")"; }

# A copy of this repository's working tree, as a repository with one release
make_shared() {
    mkdir -p "${1}"
    (cd "${SOURCE}" && git ls-files -z --cached --others --exclude-standard | while IFS= read -r -d '' file; do
        [[ ! -f "${file}" ]] || printf '%s\0' "${file}"
    done | tar --null --files-from=- --create) | tar --extract --directory "${1}"
    git -C "${1}" init --quiet
    git -C "${1}" add --all
    git -C "${1}" commit --quiet --message shared
    git -C "${1}" tag 1.0.0
}

# Makes a project in the current directory, with this repository as its submodule
make_project() {
    make_shared ../shared
    git init --quiet
    git submodule --quiet add ../shared code-quality-config 2>/dev/null
    echo output > .gitignore
    git add --all
    git commit --quiet --message project
}

commit_all() {
    git add --all
    git commit --quiet --message "${1:-change}"
}

GATE=code-quality-config/scripts/gate.sh
UPDATE=code-quality-config/scripts/update.sh
OVERRIDES=code-quality-config-overrides

# Puts a program with the given text first on the PATH
fake() {
    mkdir -p ../bin
    printf '#!/bin/bash\n%s\n' "${2}" > "../bin/${1}"
    chmod +x "../bin/${1}"
    [[ "${PATH}" == "${PWD%/*}/bin:"* ]] || export PATH="${PWD%/*}/bin:${PATH}"
}

# A docker that fails for the images that contain ${FAKE_FAIL}
fake_docker() {
    fake docker 'if [[ "${1}" == ps ]]; then exit 0; fi
echo "docker: ${*}"
[[ -z "${FAKE_FAIL:-}" || "${*}" != *"${FAKE_FAIL}"* ]]'
}

# ── The gate ──────────────────────────────────────────────────────────────────

test_gate_runs_only_what_applies() {
    make_project
    fake_docker
    expect_exit 0 "${GATE}"
    expect_output "Nothing to check"
    mkdir "a dir"
    echo 'echo' > "a dir/new.sh"
    expect_exit 0 "${GATE}" -v
    expect_output "a dir/new.sh"
    expect_output "✅ Passed: shell"
    expect_no_output "code-quality-config/scripts/gate.sh" # a submodule's files are not the project's
    expect_exit 0 "${GATE}" --list
    expect_output "▶  shell"
    expect_output "⏭️  python: no files for it"
}

test_gate_fails_and_finishes_the_rest() {
    make_project
    fake_docker
    touch a.sh b.py c.md
    export FAKE_FAIL=ruff
    expect_exit 1 "${GATE}"
    expect_output "❌ python"
    expect_output "✅ shell"
    expect_output "✅ markdown"
    expect_output "❌ Failed: python"
}

make_ordered_project() {
    make_project
    mkdir -p code-quality-config-overrides/gate.d
    cat > code-quality-config-overrides/gate.d/steps.sh << 'EOF'
record() { echo "${1}" >> output.d/order; }
for name in perf last second first other; do add_step "${name}" "${name}"; done
runs_alone perf
runs_after last second
runs_after second first
step_first() { sleep 0.3; record first; [[ ! -e output.d/fail ]]; }
step_second() { record second; }
step_last() { record last; }
step_other() { trap 'record "other stopped"; exit 1' TERM; record "other starts"; other_takes "$(cat output.d/other)" & wait "${!}"; record "other ends"; }
# A number of seconds, or until the step "last" has run
other_takes() { [[ "${1}" == last ]] || exec sleep "${1}"; timeout 30 bash -c 'until grep -qx last output.d/order; do sleep 0.05; done'; }
step_perf() { record "perf starts"; sleep 0.2; record "perf ends"; }
EOF
    mkdir output.d
    echo output.d >> .gitignore
    echo 0.6 > output.d/other
}

test_gate_runs_steps_in_order() {
    make_ordered_project
    # This one runs beside the others until the last of them is done, and only then may perf start
    echo last > output.d/other
    expect_exit 0 "${GATE}" first second last other perf
    [[ "$(grep -v "other starts" output.d/order | tr '\n' ',')" == "first,second,last,other ends,perf starts,perf ends," ]] \
        || fail "wrong order" "$(cat output.d/order)"
    echo 0 > output.d/other
    # A step that isn't chosen isn't waited for
    rm output.d/order
    expect_exit 0 "${GATE}" last
    expect_line output.d/order last
    # What needs a failed step doesn't run. The others do
    rm output.d/order
    touch output.d/fail
    expect_exit 1 "${GATE}" first second last other perf
    expect_output "⏹️  second: not run, as first failed"
    expect_output "⏹️  last: not run, as second failed"
    expect_output "❌ Failed: first (logs"
    expect_line output.d/order "perf ends"
    ! grep -q "second" output.d/order || fail "second ran"
}

test_gate_stops_at_a_failure() {
    make_ordered_project
    touch output.d/fail
    echo 20 > output.d/other
    SECONDS=0
    expect_exit 1 "${GATE}" --exit-on-failure first second other perf
    [[ "${SECONDS}" -lt 10 ]] || fail "it waited for the step that it should have stopped"
    expect_output "⏹️  Not finished: other"
    expect_line output.d/order "other stopped"
    ! grep -q "perf\|second" output.d/order || fail "it started more steps" "$(cat output.d/order)"
}

test_gate_rejects_impossible_orders() {
    make_project
    mkdir -p code-quality-config-overrides/gate.d
    printf 'add_step a "A"\nadd_step b "B"\nstep_a() { :; }\nstep_b() { :; }\nruns_after a b\nruns_after b a\n' > code-quality-config-overrides/gate.d/x.sh
    expect_exit 1 "${GATE}" a b
    expect_output "These steps wait for each other: a b"
    echo 'runs_after a nothing' >> code-quality-config-overrides/gate.d/x.sh
    expect_exit 1 "${GATE}" --list
    expect_output "names 'nothing', which is not a step"
}

test_gate_rejects_an_empty_list() {
    make_project
    mkdir -p code-quality-config-overrides/gate.d
    # shellcheck disable=SC2016  # for the module
    printf 'add_step x "X"\nstep_x() { :; }\nLATER=()\nignores_lines x "${LATER[@]}"\n' > code-quality-config-overrides/gate.d/x.sh
    expect_exit 1 "${GATE}"
    expect_output "ignores_lines x has no patterns"
}

test_gate_works_from_a_subdirectory() {
    make_project
    fake_docker
    mkdir sub
    touch a.sh
    cd sub
    ../"${GATE}" --list > ../output
    cd ..
    expect_output "▶  shell"
}

test_gate_ignores_deleted_files() {
    make_project
    fake_docker
    touch a.sh b.sh
    commit_all
    rm a.sh
    expect_exit 0 "${GATE}" -v
    expect_no_output "a.sh"
    expect_output "b.sh"
}

test_gate_settings() {
    make_project
    fake_docker
    mkdir -p "${OVERRIDES}" generated/deep
    touch a.sh b.py c.md RELEASE_NOTES.md generated/deep/d.md my.ruff
    printf 'SKIP[python]="legacy code"\nEXCLUDE[markdown]="generated/*"\nRULES[shell]="my.rc"\n' > "${OVERRIDES}/gate.conf"
    touch my.rc
    expect_exit 0 "${GATE}" -v
    expect_output "⏭️  python: skipped by gate.conf: legacy code"
    expect_no_output "generated/deep/d.md"
    expect_no_output "RELEASE_NOTES.md"
    expect_output "--rcfile my.rc"
    expect_no_output "b.py"
    # Naming it runs it all the same
    expect_exit 0 "${GATE}" -v python
    expect_output "b.py"
}

test_gate_rejects_bad_settings() {
    make_project
    fake_docker
    mkdir -p "${OVERRIDES}"
    echo 'SKIP[pyhton]="typo"' > "${OVERRIDES}/gate.conf"
    expect_exit 1 "${GATE}"
    expect_output "'pyhton', which is not a step"
    echo 'SKIP[python]=""' > "${OVERRIDES}/gate.conf"
    expect_exit 1 "${GATE}"
    expect_output "without a reason"
    echo 'SKIP[docker]="a group"; EXCLUDE[all]="x/*"' > "${OVERRIDES}/gate.conf"
    expect_exit 0 "${GATE}"
    touch a.sh
    echo 'RULES[shell]="missing.rc"' > "${OVERRIDES}/gate.conf"
    expect_exit 1 "${GATE}"
    expect_output "The rules for 'shell' are missing: missing.rc"
    expect_exit 1 "${GATE}" nonsense
    expect_output "Unknown step 'nonsense'"
}

test_gate_hooks() {
    make_project
    fake_docker
    mkdir -p "${OVERRIDES}/gate.d"
    touch a.sh b.py
    # One of its own, that fails halfway, and a replacement of a shared one
    printf 'add_step app:smoke "Smoke test"\nstep_app_smoke() {\n    echo first\n    false\n    echo second\n}\n' > "${OVERRIDES}/gate.d/app.sh"
    printf 'add_step python "My own"\nstep_python() { echo "mine, for ${#} files"; }\n' > "${OVERRIDES}/gate.d/python.sh"
    expect_exit 1 "${GATE}" -v
    expect_output "first"
    expect_no_output "second"
    expect_output "mine, for 0 files"
    expect_output "❌ Failed: app:smoke"
    expect_exit 1 "${GATE}" app
    expect_output "Checking: app:smoke"
    printf 'add_step shell "Again"\n' > "${OVERRIDES}/gate.d/other.sh"
    expect_exit 1 "${GATE}"
    expect_output "Two modules add the step 'shell'"
}

test_gate_changed_only() {
    make_project
    fake_docker
    mkdir -p "${OVERRIDES}"
    echo 'CHANGED_ONLY=true' > "${OVERRIDES}/gate.conf"
    touch a.sh b.py c.md
    commit_all
    expect_exit 0 "${GATE}" # no release yet, so everything
    expect_output "Checking: markdown python shell"
    git tag 1.0.0
    expect_exit 0 "${GATE}"
    expect_output "Nothing to check"
    echo '# x' >> b.py
    commit_all
    touch new.sh
    rm c.md
    expect_exit 0 "${GATE}"
    expect_output "Checking: python shell"
    expect_exit 0 "${GATE}" --force
    expect_output "Checking: python shell"
    git checkout --quiet -- c.md
    expect_exit 0 "${GATE}" --all
    expect_output "Checking: markdown python shell"
    # The files of a module aren't what the Go steps are for, but they do run again for them
    rm new.sh
    touch go.mod main.go
    commit_all
    git tag 1.0.2
    echo '// x' >> main.go
    expect_exit 0 "${GATE}"
    expect_output "Checking: go:lint go:vuln"
    git rm --quiet --force go.mod main.go
    commit_all
    # New rules can fail any file
    git tag 1.0.3
    git -C code-quality-config commit --quiet --allow-empty --message rules
    expect_exit 0 "${GATE}"
    expect_output "Checking: markdown python shell"
}

test_gate_ignores_insignificant_changes() {
    make_project
    mkdir -p code-quality-config-overrides/gate.d
    cat > code-quality-config-overrides/gate.d/x.sh << 'EOF'
add_step x "X" '*.txt'
step_x() { :; }
ignores_lines x '^[[:space:]]*//' '^    <version>'
EOF
    printf 'code\n// one\n    <version>1</version>\n        <version>5</version>\n' > a.txt
    git add --all
    git commit --quiet --message release
    git tag 1.0.0
    expect_x() {
        expect_exit 0 "${GATE}" --changed --list
        expect_output "${1}  x:"
        git reset --quiet --hard 1.0.0
        git clean --quiet --force
    }
    sed -i 's/one/two/; s/>1</>2</; $a\\' a.txt
    git commit --quiet --all --message bump
    expect_x "⏭️"
    sed -i 's/>5</>6</' a.txt
    expect_x "▶"
    sed -i 's/code/-- code/' a.txt
    expect_x "▶"
    echo '// only a comment' > new.txt
    expect_x "▶"
    git mv a.txt b.txt
    expect_x "▶"
    chmod +x a.txt
    expect_x "▶"
    git rm --quiet a.txt
    echo code > b.txt
    expect_x "▶"
    # Documentation of the overrides changes nothing, its settings do
    echo '# Notes' > code-quality-config-overrides/README.md
    expect_x "⏭️"
    echo '# setting' > code-quality-config-overrides/gate.conf
    expect_x "▶"
}

test_gate_fails_without_git() {
    make_project
    fake_docker
    touch a.sh
    # A git that can't list the files must not look like a project without any
    fake git "if [[ \" \${*} \" == *\" ls-files \"* ]]; then exit 128; fi; exec $(command -v git) \"\${@}\""
    expect_exit 1 "${GATE}"
    expect_output "git could not list the files"
}

# ── The linters ───────────────────────────────────────────────────────────────

# A step, a file, its good text and its broken one, and what the linter says of that
check_linter() {
    local step="${1}" file="${2}" good="${3}" broken="${4}" finding="${5}"
    make_project
    mkdir -p "$(dirname "${file}")"
    printf '%b' "${good}" > "${file}"
    expect_exit 0 "${GATE}" "${step}"
    expect_output "✅ ${step}"
    printf '%b' "${broken}" > "${file}"
    expect_exit 1 "${GATE}" "${step}"
    expect_output "${finding}"
}

test_linter_shell() {
    check_linter shell run.sh '#!/bin/bash\nname="${1}"\necho "${name}"\n' '#!/bin/bash\nname="${1}"\necho $name\n' SC2086
}

test_linter_python() {
    check_linter python run.py '# SPDX-License-Identifier: 0BSD\n"""Nothing."""\n' \
        '# SPDX-License-Identifier: 0BSD\n"""Nothing."""\n\nimport os\n' "os"
}

# Production code needs docstrings and types, and a script doesn't
test_linter_python_scripts() {
    local file text='# SPDX-License-Identifier: 0BSD\n\n\ndef same(number):\n    return number\n'
    make_project
    for file in scripts/a.py .github/scripts/b.py .claude/skills/c/c.py deep/tests/d.py; do
        mkdir -p "$(dirname "${file}")"
        printf '%b' "${text}" > "${file}"
    done
    expect_exit 0 "${GATE}" --verbose python
    expect_output "4 files of scripts, with code-quality-config/python/ruff-scripts.toml"
    # A mistake is one in a script too
    printf 'import os\n' > scripts/a.py
    expect_exit 1 "${GATE}" python
    expect_output "unused-import"
    printf '%b' "${text}" > scripts/a.py
    printf '%b' "${text}" > app.py
    expect_exit 1 "${GATE}" python
    expect_output "missing-return-annotation-for-public-function"
    expect_output "undocumented-public-function"
    # The project's own choice
    mkdir -p "${OVERRIDES}"
    echo 'PYTHON_SCRIPTS=("app.py")' > "${OVERRIDES}/gate.conf"
    expect_exit 0 "${GATE}" python
    echo 'PYTHON_SCRIPTS=("app.py") PYTHON_PRODUCTION=("scripts/*")' > "${OVERRIDES}/gate.conf"
    expect_exit 1 "${GATE}" python
    expect_output "scripts/a.py"
}

test_linter_markdown() {
    check_linter markdown README.md '# Title\n\nText\n' '# Title\n\n\n\nText\n' MD012
}

test_linter_docker() {
    check_linter docker:hadolint docker/Dockerfile 'FROM debian:13.8-slim\n' 'FROM debian:latest\n' DL3007
}

test_linter_workflows() {
    local start='name: Test\non: push\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n'
    check_linter workflows .github/workflows/test.yml "${start}      - run: echo\n" "${start}      - runs: echo\n" 'step must run script'
}

test_linter_typescript() {
    make_project
    mkdir tests
    echo '{"name":"t","version":"1.0.0","private":true}' > tests/package.json
    echo '{"name":"t","version":"1.0.0","lockfileVersion":3,"requires":true,"packages":{"":{"name":"t","version":"1.0.0"}}}' > tests/package-lock.json
    echo '{"compilerOptions":{"strict":true,"noEmit":true},"include":["**/*.ts"]}' > tests/tsconfig.json
    printf 'export const a = Number("1")\n' > tests/a.ts
    expect_exit 0 "${GATE}" typescript
    printf 'export const a: any = Number("1")\n' > tests/a.ts
    expect_exit 1 "${GATE}" typescript
    expect_output "no-explicit-any"
    # The package's own ESLint checks it
    echo '{"name":"t","version":"1.0.0","private":true,"devDependencies":{"eslint":"1.0.0"}}' > tests/package.json
    expect_exit 0 "${GATE}" typescript
}

test_linter_go() {
    make_project
    printf 'module example.com/app\n\ngo 1.27\n' > go.mod
    printf '// Package app does nothing.\npackage app\n' > app.go
    expect_exit 0 "${GATE}" go:lint
    printf '// Package app does nothing.\npackage app\nvar  X = 1\n' > app.go
    expect_exit 1 "${GATE}" go:lint
    expect_output "Not gofmt-ed:"
    printf 'FROM --platform=$BUILDPLATFORM golang:1.26.9-alpine AS build\n' > Dockerfile
    fake_docker
    expect_exit 0 "${GATE}" -v go
    expect_output "golang:1.26.9-trixie"
    expect_output "govulncheck@"
}

# ── The updater ───────────────────────────────────────────────────────────────

# A curl that answers from the files in ../web: the address with everything but letters and digits replaced by `_`
fake_web() {
    mkdir -p ../web
    printf '{"token":"t"}' > ../web/token
    fake curl 'out=/dev/stdout; previous=""
for url in "${@}"; do [[ "${previous}" != -o ]] || out="${url}"; previous="${url}"; done
case "${url}" in
    *token?*) name=token ;;
    *) name="$(sed -E "s|^https://||; s|[^A-Za-z0-9]+|_|g" <<< "${url%%\?*}")" ;;
esac
file="$(dirname "$0")/../web/${name}"
[[ -f "${file}" ]] || { echo "no such page: ${name}" >&2; exit 22; }
cat "${file}" > "${out}"'
}

# The tags of an image, as Docker Hub gives them
web_tags() {
    local repository="${1//[^A-Za-z0-9]/_}"
    shift
    jq -n '{tags: $ARGS.positional}' --args "${@}" > "../web/registry_1_docker_io_v2_${repository}_tags_list"
}

test_update_images() {
    make_project
    fake_web
    mkdir -p "${OVERRIDES}" ci
    printf 'IMAGE_FILES=("ci/*")\nHOLD[postgres]="needs a migration"\n' > "${OVERRIDES}/update.conf"
    printf 'FROM golang:1.27.4-alpine AS build\nFROM ${BASE_IMAGE}\nFROM build\nFROM eclipse-temurin:27_35-jdk\nFROM distroless/base:nonroot\nFROM nginx:1.30\n' > Dockerfile
    printf 'GO="golang:1.27.4-trixie"\nDB="postgres:18.1"\nURL="http://localhost:80"\nPORTS="10001:70"\nLONG="golang:1.27.4-trixie-extra"\n' > ci/run.sh
    printf 'services:\n  proxy:\n    image: nginx:1.30 # the proxy\n' > ci/compose.yml
    # Newer: a pre-release, a version that only exists for one of the suffixes, and a new major
    web_tags library_golang 1.27.4-alpine 1.27.4-trixie 1.27.5-alpine 1.27.5-trixie 1.27.10-alpine 1.28.0-rc1-alpine 2.0.0-alpine 2.0.0-trixie \
        1.27.4-trixie-extra
    web_tags library_eclipse-temurin 27_35-jdk 27.0.1_9-jdk 27.0.1.1_4-jdk 27.0.1_12-jre 28_1-jdk
    web_tags library_nginx 1.30 1.31 1.31.2 1.4
    export UPDATE_SUMMARY_FILE="${PWD}/../summary" UPDATE_NOTES_FILE="${PWD}/../notes"
    expect_exit 0 "${UPDATE}" images
    expect_line Dockerfile "FROM golang:1.27.4-alpine AS build"
    expect_line Dockerfile "FROM eclipse-temurin:27.0.1.1_4-jdk"
    expect_line Dockerfile "FROM nginx:1.31"
    expect_line ci/compose.yml "    image: nginx:1.31 # the proxy"
    expect_line ci/run.sh 'DB="postgres:18.1"'
    expect_line ci/run.sh 'URL="http://localhost:80"'
    expect_output "held by update.conf: needs a migration"
    expect_no_output "10001"
    expect_line ../summary "eclipse-temurin: 27_35-jdk → 27.0.1.1_4-jdk"
    expect_line ../notes "eclipse-temurin: new major version 28_1 (now 27.0.1.1_4)"
    # Without the suffix that was left behind, the others move together
    sed -i '/^LONG/d' ci/run.sh
    expect_exit 0 "${UPDATE}" images
    expect_line Dockerfile "FROM golang:1.27.5-alpine AS build"
    expect_line ci/run.sh 'GO="golang:1.27.5-trixie"'
    expect_line ../notes "golang: new major version 2.0.0 (now 1.27.5)"
}

test_update_image_digests() {
    make_project
    fake_web
    local old new
    old="$(printf 'a%.0s' {1..64})"
    new="$(printf 'b%.0s' {1..64})"
    printf 'FROM nginx:1.30.1@sha256:%s\nFROM redis:8.1.0@sha256:%s\n' "${old}" "${old}" > Dockerfile
    web_tags library_nginx 1.30.1 1.30.2
    web_tags library_redis 8.1.0 8.1.1
    printf 'HTTP/2 200\r\ndocker-content-digest: sha256:%s\r\n' "${new}" > ../web/registry_1_docker_io_v2_library_nginx_manifests_1_30_2
    expect_exit 0 "${UPDATE}" images
    expect_line Dockerfile "FROM nginx:1.30.2@sha256:${new}"
    expect_line Dockerfile "FROM redis:8.1.0@sha256:${old}" # never a new version with the old digest
}

test_update_packages() {
    make_project
    printf '%s\n' 'FROM debian:13.8-slim AS one' '# BEGIN DEBIAN PACKAGES' 'RUN apt-get install -y \' '        curl="1.0" \' '        g++="2.0"' \
        '# END DEBIAN PACKAGES' 'RUN x \' '        curl="1.0"' 'FROM debian:12.1-slim' '# BEGIN DEBIAN PACKAGES' 'RUN apt-get install -y \' \
        '        curl="0.5" \' '        gone="1"' '# END DEBIAN PACKAGES' > Dockerfile
    fake docker 'case "${*}" in
    *debian:13.8-slim*) printf "curl:\n  Candidate: 1.1+deb13u1\ng++:\n  Candidate: 2.1\n" ;;
    *) printf "curl:\n  Candidate: 0.6\ngone:\n  Candidate: (none)\n" ;;
esac'
    expect_exit 0 "${UPDATE}" packages
    expect_output "has no package 'gone', leaving the whole block"
    expect_output "Not updated, see their output: packages"
    diff -u - Dockerfile > output <<< "$(printf '%s\n' 'FROM debian:13.8-slim AS one' '# BEGIN DEBIAN PACKAGES' 'RUN apt-get install -y \' \
        '        curl="1.1+deb13u1" \' '        g++="2.1"' '# END DEBIAN PACKAGES' 'RUN x \' '        curl="1.0"' 'FROM debian:12.1-slim' \
        '# BEGIN DEBIAN PACKAGES' 'RUN apt-get install -y \' '        curl="0.5" \' '        gone="1"' '# END DEBIAN PACKAGES')" \
        || fail "the Dockerfile is not as expected"
}

test_modules_cannot_share_a_function() {
    make_project
    mkdir -p code-quality-config-overrides/update.d
    printf 'add_update mine "Mine"\nupdate_mine() { report a 1 2; }\nupdate_images() { :; }\n' > code-quality-config-overrides/update.d/99-mine.sh
    expect_exit 1 "${UPDATE}" --list
    expect_output "99-mine.sh has a function whose name is taken: update_images"
}

test_update_never_touches_protected_files() {
    make_project
    fake_web
    mkdir -p docker "compose/my app" code-quality-config-overrides/update.d
    web_tags library_debian 13.4 13.5
    echo 'FROM debian:13.4' | tee Dockerfile docker/Dockerfile > "compose/my app/Dockerfile"
    echo '    image: debian:13.4' | tee ci.yml > compose/app.yml
    echo 'PROTECTED=(compose docker); IMAGE_FILES=("*.yml")' > code-quality-config-overrides/update.conf
    git add --all
    expect_exit 0 "${UPDATE}" images
    expect_line Dockerfile "FROM debian:13.5"
    expect_line ci.yml "    image: debian:13.5"
    expect_line docker/Dockerfile "FROM debian:13.4"
    expect_line "compose/my app/Dockerfile" "FROM debian:13.4"
    expect_line compose/app.yml "    image: debian:13.4"
    # An update that finds its files by itself is caught
    printf 'add_update mine "Mine"\nupdate_mine() { echo x >> compose/app.yml; }\n' > code-quality-config-overrides/update.d/99-mine.sh
    expect_exit 1 "${UPDATE}" mine
    expect_output "An update changed a protected file, which must never happen: compose docker"
    printf 'add_update mine "Mine"\nupdate_mine() { rm docker/Dockerfile; }\n' > code-quality-config-overrides/update.d/99-mine.sh
    expect_exit 1 "${UPDATE}" mine
    expect_output "An update changed a protected file"
    echo 'PROTECTED=(composed)' > code-quality-config-overrides/update.conf
    expect_exit 1 "${UPDATE}" --list
    expect_output "protects 'composed', but no file matches it"
}

test_update_java() {
    make_project
    fake_web
    mkdir -p .github/workflows
    printf '<java-release>27</java-release>\n<maven-release>3.10.2</maven-release>\n' > pom.xml
    printf '          java-version: "27"\n          maven-version: %s\n' "'3.10.2'" > .github/workflows/test.yml
    printf 'FROM eclipse-temurin:27.0.1_9-jdk\nFROM maven:3.10.3-eclipse-temurin-27\nFROM maven:3.10.3\n' > Dockerfile
    echo '{"most_recent_feature_release":28}' > ../web/api_adoptium_net_v3_info_available_releases
    web_tags library_eclipse-temurin 27.0.1_9-jdk 28_36-jdk 28.0.1_7-jdk 28.0.2_1-jre
    web_tags library_maven 3.10.3 3.10.3-eclipse-temurin-27
    # Maven follows its image. Java stays, as Maven has no image for 28 yet
    expect_exit 0 "${UPDATE}" java
    expect_output "java: 28 is out, but maven:3.10.3-eclipse-temurin-27 has no image for it yet"
    expect_line pom.xml "<java-release>27</java-release>"
    expect_line pom.xml "<maven-release>3.10.3</maven-release>"
    expect_line .github/workflows/test.yml "          maven-version: '3.10.3'"
    expect_line Dockerfile "FROM eclipse-temurin:27.0.1_9-jdk"
    web_tags library_maven 3.10.3 3.10.3-eclipse-temurin-27 3.10.3-eclipse-temurin-28
    expect_exit 0 "${UPDATE}" java
    expect_line pom.xml "<java-release>28</java-release>"
    expect_line .github/workflows/test.yml '          java-version: "28"'
    expect_line Dockerfile "FROM eclipse-temurin:28.0.1_7-jdk"
    expect_line Dockerfile "FROM maven:3.10.3-eclipse-temurin-28"
    expect_line Dockerfile "FROM maven:3.10.3"
}

# ai-sandbox's layers: the versions a project gives them, and what ai-sandbox pins itself
test_update_sandbox_layers() {
    local sha1 sha256
    sha1="$(printf 'b%.0s' {1..40})"
    sha256="$(printf 'c%.0s' {1..64})"
    make_project
    fake_web
    printf 'ARG PLAYWRIGHT_VERSION=1.60.0\nARG BASE_IMAGE=base:unset\nFROM ${BASE_IMAGE}\n' > Dockerfile
    echo '{"version":"1.66.1"}' > ../web/registry_npmjs_org_playwright_latest
    expect_exit 0 "${UPDATE}" playwright imagemagick android-tools # the last two have nothing to do
    expect_line Dockerfile "ARG PLAYWRIGHT_VERSION=1.66.1"

    mkdir -p image/android
    printf '%s\n' 'RUN curl "https://dl.google.com/android/repository/commandlinetools-linux-100_latest.zip"; \' \
        "    echo \"$(printf 'a%.0s' {1..40})  /tmp/cmdline-tools.zip\" | sha1sum -c -" \
        'ENV IMAGEMAGICK_VERSION=7.1.2-1' "ENV IMAGEMAGICK_SHA256=$(printf 'a%.0s' {1..64})" > image/android/Dockerfile
    printf '%s\n' '<remotePackage path="cmdline-tools;latest">' '<revision><major>24</major>' '<minor>0</minor>' '</revision>' '<archive>' \
        "<checksum type=\"sha1\">${sha1}</checksum>" '<url>commandlinetools-linux-200_latest.zip</url>' '<host-os>linux</host-os>' '</archive>' \
        '<channelRef ref="channel-0"/>' '</remotePackage>' > ../web/dl_google_com_android_repository_repository2_3_xml
    touch ../web/dl_google_com_android_repository_commandlinetools_linux_200_latest_zip
    echo '{"tag_name":"7.1.2-39"}' > ../web/api_github_com_repos_ImageMagick_ImageMagick_releases_latest
    echo "{\"assets\":[{\"name\":\"ImageMagick-7.1.2-39-x86_64.AppImage\",\"digest\":\"sha256:${sha256}\"}]}" \
        > ../web/api_github_com_repos_ImageMagick_ImageMagick_releases_tags_7_1_2_39
    expect_exit 0 "${UPDATE}" imagemagick android-tools
    expect_line image/android/Dockerfile 'RUN curl "https://dl.google.com/android/repository/commandlinetools-linux-200_latest.zip"; \'
    expect_line image/android/Dockerfile "    echo \"${sha1}  /tmp/cmdline-tools.zip\" | sha1sum -c -"
    expect_line image/android/Dockerfile "ENV IMAGEMAGICK_VERSION=7.1.2-39"
    expect_line image/android/Dockerfile "ENV IMAGEMAGICK_SHA256=${sha256}"

    # The versions that the android layer gets must be those that the project builds with
    mkdir -p gradle ai-sandbox-configuration
    printf 'compileSdk=37\ncompileSdkMinor=2\nbuildToolsVersion=36.0.0\nndkVersion=30.0.1\n' > gradle/android-sdk.properties
    echo 'toolchainVersion=25' > gradle/gradle-daemon-jvm.properties
    printf 'ARG ANDROID_PLATFORM=37.2\nARG ANDROID_BUILD_TOOLS=36.0.0\nARG ANDROID_NDK=29.0.1\nARG EMULATOR_API=37.0\n' \
        > ai-sandbox-configuration/Dockerfile
    touch gradle/libs.versions.toml
    expect_exit 1 "${UPDATE}" imagemagick
    expect_output "NDK DIVERGED"
    expect_no_output "Android platform DIVERGED"
    expect_no_output "Build-tools DIVERGED"
    sed -i 's/^ndkVersion=.*/ndkVersion=29.0.1/' gradle/android-sdk.properties
    expect_exit 0 "${UPDATE}" imagemagick
}

# Everything moves to its newest version, and nothing is built: the gradlew here fails for all but the move of the JDK
test_update_android() {
    local version metadata
    make_project
    fake_web
    mkdir -p gradle/wrapper app/android ai-sandbox-configuration
    printf 'compileSdk=36\ncompileSdkMinor=0\nbuildToolsVersion=36.0.0\nndkVersion=29.0.1\n' > gradle/android-sdk.properties
    printf 'toolchainVersion=25\ntoolchainVendor=adoptium\n' > gradle/gradle-daemon-jvm.properties
    echo 'distributionUrl=https\://services.gradle.org/distributions/gradle-9.1.0-bin.zip' > gradle/wrapper/gradle-wrapper.properties
    printf '%s\n' '[versions]' 'agp = "9.0.0"' 'billing = "9.1.0"' 'core = "1.0.0"' '# @update hold' 'kept = "1.0.0"' '[libraries]' \
        'billing = { group = "com.example", name = "billing", version.ref = "billing" }' \
        'core = { group = "com.example", name = "core", version.ref = "core" }' \
        'kept = { group = "com.example", name = "kept", version.ref = "kept" }' '[plugins]' \
        'app = { id = "com.android.application", version.ref = "agp" }' > gradle/libs.versions.toml
    echo '    id("com.example.settings") version "1.0.0"' > settings.gradle.kts
    touch app/android/build.gradle.kts
    printf '%s\n' 'FROM eclipse-temurin:25.0.1_1-jdk AS jdk' 'ARG ANDROID_PLATFORM=36' 'ARG ANDROID_BUILD_TOOLS=36.0.0' \
        'ARG ANDROID_NDK=29.0.1' 'ARG EMULATOR_API=36.0' > ai-sandbox-configuration/Dockerfile
    for version in 'platforms;android-36' 'platforms;android-37.0' 'ndk;29.0.1' 'ndk;30.0.2' 'ndk;31.0.1'; do
        printf '<remotePackage path="%s">\n<channelRef ref="channel-0"/>\n</remotePackage>\n' "${version}"
    done > ../web/dl_google_com_android_repository_repository2_3_xml
    for version in 36.0 37.0; do
        printf '<remotePackage path="system-images;android-%s;google_apis;x86_64">\n<channelRef ref="channel-0"/>\n</remotePackage>\n' "${version}"
    done > ../web/dl_google_com_android_repository_sys_img_google_apis_sys_img2_3_xml
    echo '[{"version": "9.1.0"}, {"version": "10.0"}]' \
        | jq 'map(. + {snapshot: false, nightly: false, releaseNightly: false, rcFor: "", milestoneFor: "", broken: false})' \
        > ../web/services_gradle_org_versions_all
    echo '{"available_lts_releases": [21, 25, 29]}' > ../web/api_adoptium_net_v3_info_available_releases
    web_tags library/eclipse-temurin 25.0.1_1-jdk 29.0.1_9-jdk
    for metadata in com_example_billing:9.1.0:9.2.1 com_example_kept:1.0.0:2.0.0 com_example_core:1.0.0:2.0.0:3.0.0 \
        com_android_application_com_android_application_gradle_plugin:9.0.0 \
        com_example_settings_com_example_settings_gradle_plugin:1.0.0:2.0.0; do
        tr : '\n' <<< "${metadata#*:}" | sed 's|.*|<version>&</version>|' > "../web/dl_google_com_android_maven2_${metadata%%:*}_maven_metadata_xml"
    done
    # No Android has this compileSdk yet
    fake unzip 'cat "${2}"'
    echo 'minCompileSdk=99' > ../web/dl_google_com_android_maven2_com_example_core_3_0_0_core_3_0_0_aar
    printf '%s\n' '#!/usr/bin/env bash' 'echo "${*}" >> ../gradle-runs' '[[ "${*}" == *updateDaemonJvm* ]] || exit 1' \
        'sed -i "s/^toolchainVersion=.*/toolchainVersion=29/" gradle/gradle-daemon-jvm.properties' > gradlew
    chmod +x gradlew
    unset ANDROID_HOME ANDROID_SDK_ROOT

    printf 'HOLD[%s]="not yet"\n' compileSdk ndk gradle java com.example.settings > update.conf
    mkdir -p "${OVERRIDES}"
    mv update.conf "${OVERRIDES}/update.conf"
    expect_exit 0 "${UPDATE}" android
    expect_output "ndk: held by update.conf: not yet"
    # The catalog has its own way to hold a version
    expect_output "billing: 9.1.0 → 9.2.1"
    expect_line gradle/android-sdk.properties "compileSdk=36"
    expect_line gradle/android-sdk.properties "ndkVersion=29.0.1"
    expect_line gradle/gradle-daemon-jvm.properties "toolchainVersion=25"
    grep -q 'gradle-9.1.0-bin' gradle/wrapper/gradle-wrapper.properties || fail "Gradle was not held"
    expect_line settings.gradle.kts '    id("com.example.settings") version "1.0.0"'
    [[ ! -e ../gradle-runs ]] || fail "Gradle was run"

    rm "${OVERRIDES}/update.conf"
    expect_exit 0 "${UPDATE}" android
    expect_line gradle/libs.versions.toml 'billing = "9.2.1"'
    expect_line gradle/libs.versions.toml 'core = "2.0.0"'
    expect_output "core: 3.0.0 can't be used yet: com.example:core:3.0.0 needs compileSdk 99 (project: 37)"
    expect_line gradle/libs.versions.toml 'kept = "1.0.0"'
    expect_line gradle/android-sdk.properties "compileSdk=37"
    expect_line gradle/android-sdk.properties "ndkVersion=31.0.1"
    expect_line ai-sandbox-configuration/Dockerfile "ARG ANDROID_PLATFORM=37.0"
    expect_line ai-sandbox-configuration/Dockerfile "ARG ANDROID_NDK=31.0.1"
    expect_line ai-sandbox-configuration/Dockerfile "ARG EMULATOR_API=37.0"
    expect_line ai-sandbox-configuration/Dockerfile "FROM eclipse-temurin:29.0.1_9-jdk AS jdk"
    expect_line gradle/gradle-daemon-jvm.properties "toolchainVersion=29"
    grep -q 'gradle-10.0-bin' gradle/wrapper/gradle-wrapper.properties || fail "Gradle was not updated"
    expect_line settings.gradle.kts '    id("com.example.settings") version "2.0.0"'
    [[ "$(wc -l < ../gradle-runs)" -eq 1 ]] || fail "the project was built: $(cat ../gradle-runs)"
}

# The NDK's faults are only warnings in a build
test_android_check_ndk() {
    local check="code-quality-config/scripts/android/ci/check_ndk.sh"
    make_project
    mkdir -p app/android
    echo 'debugSymbolLevel = "SYMBOL_TABLE"' > app/android/build.gradle.kts
    cat > gradlew <<'EOF'
#!/usr/bin/env bash
case "${*}" in
    *:tasks*) printf '%s - x\n' stripGithubDebugDebugSymbols stripPlayDebugDebugSymbols stripPlayDebugAndroidTestDebugSymbols \
        extractPlayReleaseNativeSymbolTables extractPlayNonMinifiedReleaseNativeSymbolTables ;;
    *)
        echo "${*}" > ../gradle-run
        echo "${NDK_SAYS:-}"
        [[ -z "${NDK_SYMBOLS:-}" ]] || {
            mkdir -p app/android/build/intermediates/native_symbol_tables/playRelease
            touch app/android/build/intermediates/native_symbol_tables/playRelease/a.so.sym
        }
        ;;
esac
EOF
    chmod +x gradlew
    NDK_SYMBOLS=true expect_exit 0 "${check}"
    grep -q ':app:android:extractPlayReleaseNativeSymbolTables --rerun :app:android:stripGithubDebugDebugSymbols --rerun :app:android:stripPlayDebugDebugSymbols --rerun$' \
        ../gradle-run || fail "not the tasks of the app's variants: $(cat ../gradle-run)"
    NDK_SYMBOLS=true NDK_SAYS="Unable to strip the following libraries" expect_exit 1 "${check}"
    expect_output "The NDK can't process the app's native libraries"
    expect_exit 1 "${check}"
    expect_output "The NDK extracted no symbols"
    NDK_SYMBOLS=true expect_exit 0 "${check}" :app:android:mine
    grep -q ' :app:android:mine --rerun$' ../gradle-run || fail "not the project's own task"
}

# The project's own image is set by its release, whether git or GitHub's runner says what the project is called
test_update_leaves_own_image() {
    make_project
    fake_web
    echo '  image: some/project:1.0.0' > docker-compose.yml
    git remote add origin git@github.com:Some/Project.git
    mkdir -p "${OVERRIDES}"
    echo 'IMAGE_FILES=(docker-compose.yml)' > "${OVERRIDES}/update.conf"
    git add -A
    GITHUB_REPOSITORY="" expect_exit 0 "${UPDATE}" images
    expect_output "some/project: this project's own image"
    git remote remove origin
    GITHUB_REPOSITORY=some/Project expect_exit 0 "${UPDATE}" images
    expect_output "some/project: this project's own image"
    expect_line docker-compose.yml "  image: some/project:1.0.0"
}

test_release_notes() {
    local notes=code-quality-config/scripts/release/notes.sh
    make_project
    export GITHUB_REPOSITORY=some/project
    git commit -q --allow-empty -m "[Old] Before the release"
    git tag 1.2.3
    git tag readme-assets
    git commit -q --allow-empty -m "[CI] Prepare next version: 1.2.4"
    git commit -q --allow-empty -m "[Export/Import] A category | with a slash"
    git commit -q --allow-empty -m "No category" -m "[ci] A line of the body
not a line of its own"
    git commit -q --allow-empty -m "[AI tools] With a space"
    expect_exit 0 "${notes}"
    expect_output "## Changes since 1.2.3:"
    expect_output "**[Export/Import]**"
    expect_output "] A category | with a slash"
    expect_output "**[AI tools]**"
    expect_output "**[Uncategorised]**"
    expect_output "] A line of the body"
    ! grep -qE "Before the release|Prepare next|not a line|Docker image" "output" || fail "listed what it shouldn't" "$(cat "output")"
    # The project's own notes come first, then the image. A workflow gets all of it as an output
    echo "Read this" > RELEASE_NOTES.md
    GITHUB_OUTPUT="${PWD}/../output" CHANGELOG_FIRST="CI" CHANGELOG_REST="Others" expect_exit 0 "${notes}" --image some/image:1.2.4
    [[ "$(head -1 "output")" == "Read this" ]] || fail "the project's notes aren't first"
    expect_output "[docker pull some/image:1.2.4](https://hub.docker.com/r/some/image/tags)"
    [[ "$(grep -nE '^\*' "output" | cut -d: -f2- | head -2 | tr '\n' ' ')" == "**[ci]** *Others:* " ]] || fail "wrong order" "$(cat "output")"
    grep -q '^body<<END_OF_NOTES_' ../output || fail "no output for the workflow"
    # Nothing since the release, and no release at all
    git tag 1.2.4
    rm RELEASE_NOTES.md
    expect_exit 0 "${notes}"
    expect_output "- No notable changes"
    git tag -d 1.2.3 1.2.4 > /dev/null
    expect_exit 0 "${notes}"
    expect_output "] Before the release"
}

test_release_bump() {
    local bump=code-quality-config/scripts/release/bump.sh
    make_project
    echo 1.2.9 > VERSION
    echo "Some notes" > RELEASE_NOTES.md
    echo old > example.yml
    git add -A && git commit -qm "[Test] Files"
    echo new > example.yml
    git add example.yml
    echo local > unrelated
    expect_exit 0 "${bump}" 1.2.9
    expect_line VERSION 1.2.10
    [[ ! -s RELEASE_NOTES.md ]] || fail "the notes aren't empty"
    [[ "$(git log -1 --format=%s)" == "[CI] Prepare next version: 1.2.10" ]] || fail "wrong message"
    [[ "$(git show --name-only --format= | LC_ALL=C sort | tr '\n' ' ')" == "RELEASE_NOTES.md VERSION example.yml " ]] || fail "wrong files"
    expect_exit 1 "${bump}" 1.2
}

# The step of the shared workflow, as it is there
test_licence_year() {
    local step="../step.sh" owner=zodac.net # apart, or the real update would change the lines below every year
    make_project
    awk '/^ *id: year$/ { found = 1 } found && /^ *run: \|$/ { inside = 1; next } inside && /^      - / { exit } inside { sub(/^ {10}/, ""); print }' \
        "${SOURCE}/.github/workflows/yearly_license.yml" > "${step}"
    export GITHUB_OUTPUT="${PWD}/../step_output" GITHUB_STEP_SUMMARY=/dev/null LICENSE_YEAR=2027
    printf 'Copyright (c) 2025 %s\n' "${owner}" > LICENSE
    printf '# Copyright (c) 2025-2026 %s\n' "${owner}" > "a file.py"
    printf '# Copyright (c) 2019-2026 %s\n# Copyright (c) 2025-2026 someone.else\n' "${owner}" > other.py
    mkdir -p .github/workflows
    cp "a file.py" .github/workflows/some.yml
    git add -A && git commit -qm "[Test] Files"
    expect_exit 0 bash -e "${step}"
    expect_line LICENSE "Copyright (c) 2025-2027 ${owner}"
    expect_line "a file.py" "# Copyright (c) 2025-2027 ${owner}"
    expect_line other.py "# Copyright (c) 2019-2026 ${owner}"
    expect_line other.py "# Copyright (c) 2025-2026 someone.else"
    expect_line .github/workflows/some.yml "# Copyright (c) 2025-2026 ${owner}"
    grep -qx "changed=true" "${GITHUB_OUTPUT}" || fail "it says that nothing changed"
    # Again in the same year: nothing to do
    git commit -qm "[Test] Year"
    : > "${GITHUB_OUTPUT}"
    expect_exit 0 bash -e "${step}"
    grep -qx "changed=false" "${GITHUB_OUTPUT}" || fail "it changed something again"
    # The pom's first year is the one of the headers, and LICENSE keeps its own
    printf '<initial-year>2019</initial-year>\n' > pom.xml
    git add -A && git commit -qm "[Test] Pom"
    LICENSE_YEAR=2028 expect_exit 0 bash -e "${step}"
    expect_line other.py "# Copyright (c) 2019-2028 ${owner}"
    expect_line "a file.py" "# Copyright (c) 2025-2027 ${owner}"
    expect_line LICENSE "Copyright (c) 2025-2028 ${owner}"
    echo "Another licence" > LICENSE
    expect_exit 1 bash -e "${step}"
}

test_commit_message_hook() {
    local hook=code-quality-config/scripts/hooks/commit-msg.sh subject
    make_project
    for subject in "[Docs] Text" "[Export/Import] Text" $'# comment\n\n[A b] Text' "Merge branch 'x'" "fixup! x"; do
        echo "${subject}" > ../message
        expect_exit 0 "${hook}" ../message
    done
    for subject in "Text" "[Docs]Text" "[ Docs] Text" "[] Text" "" "[Docs]  Text"; do
        echo "${subject}" > ../message
        expect_exit 1 "${hook}" ../message
    done
}

test_update_node_and_npm_pins() {
    make_project
    fake_web
    fake docker ':'
    mkdir -p .github/workflows "${OVERRIDES}"
    printf 'FROM node:26.15.1-alpine\nRUN npx playwright@1.60.0 install-deps\n' > Dockerfile
    printf "          node-version: '26.1.0'\n          node-version: 26\n" > .github/workflows/test.yml
    printf '{\n  "devDependencies": {\n    "@a/b": "1.2.3",\n    "c": "^1.0.0",\n    "@playwright/test": "1.66.1"\n  }\n}\n' > package.json
    echo '{"packages":{"":{"devDependencies":{"@a/b":"1.2.3"}},"node_modules/@a/b":{"version":"1.2.3"}}}' > package-lock.json
    echo '{"version":"1.66.1"}' > ../web/registry_npmjs_org_playwright_test_latest
    echo '{"version":"1.4.0"}' > ../web/registry_npmjs_org_a_2fb_latest
    # Not the pre-release, the withdrawn one, the one above latest, or the new major
    echo '{"dist-tags":{"latest":"1.4.0"},"versions":{"1.2.3":{},"1.3.0":{},"1.4.0-rc.1":{},"1.4.0":{"deprecated":"broken"},"1.5.0":{},"2.0.0":{}}}' \
        > ../web/registry_npmjs_org_a_2fb
    expect_exit 0 "${UPDATE}" node npm playwright
    expect_line .github/workflows/test.yml "          node-version: '26.15.1'"
    expect_line .github/workflows/test.yml "          node-version: 26"
    expect_line Dockerfile "RUN npx playwright@1.66.1 install-deps"
    expect_line package.json '    "@a/b": "1.2.3",'
    expect_output "@a/b: new version 1.4.0 (now 1.2.3)"
    echo 'NPM_PINS=true' > "${OVERRIDES}/update.conf"
    expect_exit 0 "${UPDATE}" npm
    expect_line package.json '    "@a/b": "1.3.0",'
    expect_line package.json '    "c": "^1.0.0",'
}

test_update_alpine_packages() {
    make_project
    fake docker 'printf "imagemagick:\n  Candidate: 7.1.2.38-r0\nwebp:\n  Candidate: 1.5.0-r0\n"'
    printf 'FROM node:26.15.1-alpine\n# BEGIN ALPINE PACKAGES\nRUN apk add --no-cache \\\n    imagemagick="7.1.2.1-r0" \\\n    webp="1.5.0-r0"\n# END ALPINE PACKAGES\n' > Dockerfile
    expect_exit 0 "${UPDATE}" packages
    expect_line Dockerfile '    imagemagick="7.1.2.38-r0" \'
    expect_line Dockerfile '    webp="1.5.0-r0"'
}

test_update_maven_parent() {
    make_project
    fake_web
    fake docker ':'
    printf '<project>\n  <parent>\n    <groupId>net.zodac</groupId>\n    <artifactId>parent-pom</artifactId>\n    <version>1.2.4</version>\n  </parent>\n  <version>1.0.0</version>\n  <java-release>27</java-release>\n  <maven-release>3.10.3</maven-release>\n</project>\n' > pom.xml
    echo '<version>1.2.4</version><version>1.2.10</version><version>1.3.0-rc1</version><version>2.0.0</version>' | sed 's/></>\n</g' \
        > ../web/repo1_maven_org_maven2_net_zodac_parent_pom_maven_metadata_xml
    expect_exit 0 "${UPDATE}" maven
    expect_line pom.xml "    <version>1.2.10</version>"
    expect_line pom.xml "  <version>1.0.0</version>"
    expect_output "parent-pom: new major version 2.0.0 (now 1.2.10)"
}

test_update_maven_held_and_fixed_versions() {
    make_project
    fake_web
    # Moves every property in both files that it isn't told to leave alone, as Maven does
    fake docker '
        excluded=",$(printf "%s\n" "${@}" | sed -n "s/^-DexcludeProperties=//p"),"
        for name in caffeine.version binaries.version jooq.version module.version; do
            [[ "${excluded}" == *",${name},"* ]] || sed -i "s|<${name}>1.0<|<${name}>2.0<|" pom.xml module/pom.xml
        done'
    mkdir module code-quality-config-overrides
    cat > pom.xml << 'EOT'
<project>
  <artifactId>project</artifactId>
  <version>1.0.0</version>
  <java-release>27</java-release>
  <maven-release>3.10.3</maven-release>
  <caffeine.version>1.0</caffeine.version>
  <binaries.version>1.0</binaries.version>
  <jooq.version>1.0</jooq.version>
  <dependency>
    <groupId>io.zonky</groupId>
    <artifactId>binaries-bom</artifactId>
    <version>${binaries.version}</version>
  </dependency>
  <!-- <dependency><artifactId>gone</artifactId><version>1.0</version></dependency> -->
</project>
EOT
    cat > module/pom.xml << 'EOT'
<project>
  <module.version>1.0</module.version>
  <dependency>
    <groupId>com.example</groupId>
    <artifactId>fixed</artifactId>
    <version>2.17.0</version>
  </dependency>
  <dependency>
    <artifactId>held-and-fixed</artifactId>
    <version>1.5</version>
  </dependency>
  <plugin>
    <artifactId>fixed-plugin</artifactId>
    <version>3.1</version>
  </plugin>
</project>
EOT
    # By the property, and by the artifact
    printf 'HOLD[caffeine.version]="as a test"\nHOLD[binaries-bom]="the version of the image"\nHOLD[held-and-fixed]="on purpose"\n' \
        > code-quality-config-overrides/update.conf
    expect_exit 0 "${UPDATE}" maven
    expect_line pom.xml "  <caffeine.version>1.0</caffeine.version>"
    expect_line pom.xml "  <binaries.version>1.0</binaries.version>"
    expect_line pom.xml "  <jooq.version>2.0</jooq.version>"
    expect_output "caffeine.version: held by update.conf: as a test"
    expect_output "binaries.version: held by update.conf: the version of the image"
    expect_output "jooq.version: 1.0 → 2.0"
    expect_output "module.version: 1.0 → 2.0"
    expect_output "fixed: not checked, as module/pom.xml has its version (2.17.0) without a property"
    expect_output "fixed-plugin: not checked, as module/pom.xml has its version (3.1) without a property"
    expect_no_output "held-and-fixed: not checked"
    expect_no_output "gone: not checked"
    expect_no_output "project: not checked"
}

test_update_requirements() {
    make_project
    fake_web
    mkdir python
    printf '# packages\nfoo>=1.9.0\nbar==1.0\nbaz>=2.0\n' > python/requirements.txt
    echo '{"info":{"version":"1.10.0"}}' > ../web/pypi_org_pypi_foo_json
    echo '{"info":{"version":"3.0rc1"}}' > ../web/pypi_org_pypi_baz_json
    expect_exit 0 "${UPDATE}" requirements
    expect_line python/requirements.txt "foo>=1.10.0"
    expect_line python/requirements.txt "bar==1.0"
    expect_line python/requirements.txt "baz>=2.0"
}

test_update_actions() {
    make_project
    fake_web
    local old new file=.github/workflows/test.yml
    old="$(printf 'a%.0s' {1..40})"
    new="$(printf 'b%.0s' {1..40})"
    mkdir -p .github/workflows
    printf '      - uses: %s\n' "some/action@v1.2.0" "some/action/sub@v1.2.0" "other/pinned@${old} # v2.0.0" "third/ahead@v9.0.0" "fourth/rc@v1.0.0" \
        "./local" "fifth/branch@main" > "${file}"
    echo '{"tag_name":"v1.10.0"}' > ../web/api_github_com_repos_some_action_releases_latest
    echo '{"tag_name":"v2.1.0"}' > ../web/api_github_com_repos_other_pinned_releases_latest
    echo "{\"sha\":\"${new}\"}" > ../web/api_github_com_repos_other_pinned_commits_v2_1_0
    echo '{"tag_name":"v8.0.0"}' > ../web/api_github_com_repos_third_ahead_releases_latest
    # A release candidate that isn't marked as one, and a fix for an old version that is more recent than the newest
    echo '{"tag_name":"v2.0.0-rc-1"}' > ../web/api_github_com_repos_fourth_rc_releases_latest
    jq -n '[$ARGS.positional[] | {tag_name: ., draft: false, prerelease: false}]' --args v2.0.0-rc-1 v1.0.9 v1.3.0 > ../web/api_github_com_repos_fourth_rc_releases
    mkdir -p "${OVERRIDES}"
    echo 'ACTIONS_APPLY=false' > "${OVERRIDES}/update.conf"
    cp "${file}" ../before
    expect_exit 0 "${UPDATE}" actions
    expect_output "some/action: v1.2.0 → v1.10.0"
    cmp ../before "${file}" || fail "ACTIONS_APPLY=false changed the workflow"
    rm "${OVERRIDES}/update.conf"
    expect_exit 0 "${UPDATE}" actions
    expect_line "${file}" "      - uses: some/action@v1.10.0"
    expect_line "${file}" "      - uses: some/action/sub@v1.10.0"
    expect_line "${file}" "      - uses: other/pinned@${new} # v2.1.0"
    expect_line "${file}" "      - uses: third/ahead@v9.0.0"
    expect_line "${file}" "      - uses: fourth/rc@v1.3.0"
    expect_line "${file}" "      - uses: fifth/branch@main"
}

test_update_submodules_and_restarts() {
    make_project
    # A stand-in for ai-sandbox, which has to be moved by its own command
    mkdir -p ../sandbox/image/base
    printf '%s\n' '#!/bin/bash' 'update() { git -C "$(dirname "$0")" checkout --quiet "refs/tags/${1}"; echo "moved itself"; }' '"${@}"' > ../sandbox/sandbox.sh
    chmod +x ../sandbox/sandbox.sh
    touch ../sandbox/image/base/Dockerfile
    git -C ../sandbox init --quiet
    git -C ../sandbox add --all
    git -C ../sandbox commit --quiet --message one
    git -C ../sandbox tag 1.9.0
    git submodule --quiet add ../sandbox ai-sandbox 2>/dev/null
    commit_all
    git -C ../sandbox commit --quiet --allow-empty --message two
    git -C ../sandbox tag 1.10.0
    git -C ../sandbox tag 2.0.0-rc1
    # One that is ahead of its newest release doesn't go back to it
    git init --quiet ../ahead
    git -C ../ahead commit --quiet --allow-empty --message one
    git -C ../ahead tag 1.0.0
    git -C ../ahead commit --quiet --allow-empty --message two
    git submodule --quiet add ../ahead ahead 2>/dev/null
    # One that is held isn't even fetched, as it may be private
    git clone --quiet ../ahead ../private
    git submodule --quiet add ../private private 2>/dev/null
    rm -rf ../private
    mkdir -p "${OVERRIDES}"
    echo 'HOLD[private]="no access"' > "${OVERRIDES}/update.conf"
    commit_all
    # The new release of the scripts has a module that this one hasn't
    printf 'add_update fresh "From the new release"\nupdate_fresh() { report fresh 1 2; }\n' > ../shared/scripts/update.d/95-fresh.sh
    git -C ../shared add --all
    git -C ../shared commit --quiet --message new
    git -C ../shared tag 1.0.1
    export UPDATE_SUMMARY_FILE="${PWD}/../summary"
    expect_exit 0 "${UPDATE}"
    expect_output "moved itself"
    expect_output "private: held by update.conf: no access"
    expect_output "ahead: 1.0.0-1-g"
    expect_no_output "ahead: 1.0.0-1-g$(git -C ../ahead rev-parse --short HEAD) → 1.0.0"
    expect_output "Starting again"
    expect_line ../summary "ai-sandbox: 1.9.0 → 1.10.0"
    expect_line ../summary "code-quality-config: 1.0.0 → 1.0.1"
    expect_line ../summary "fresh: 1 → 2"
    [[ "$(git -C ai-sandbox describe --tags)" == 1.10.0 ]] || fail "ai-sandbox is not on 1.10.0"
}

test_update_hooks_and_settings() {
    make_project
    mkdir -p "${OVERRIDES}/update.d"
    printf 'add_update mine "My own"\nupdate_mine() { echo changed > mine; false; echo later > mine; }\nadd_check agree\nagree() { [[ ! -f drift ]]; }\n' \
        > "${OVERRIDES}/update.d/15-mine.sh"
    echo 'SKIP[submodules]="not now"' > "${OVERRIDES}/update.conf"
    expect_exit 0 "${UPDATE}"
    expect_output "submodules: skipped by update.conf: not now"
    expect_output "Not updated, see their output: mine"
    expect_line mine changed
    touch drift
    expect_exit 1 "${UPDATE}" mine
    expect_output "not consistent"
    expect_exit 0 "${UPDATE}" --list
    expect_output "▶  mine: My own"
    echo 'SKIP[nonsense]="x"' > "${OVERRIDES}/update.conf"
    expect_exit 1 "${UPDATE}"
    expect_output "'nonsense', which is not an update"
}

# ── Entry point ───────────────────────────────────────────────────────────────

tests=("${@}")
[[ "${#tests[@]}" -gt 0 ]] || mapfile -t tests < <(compgen -A function test_)
declare -A test_of=()
for test in "${tests[@]}"; do
    mkdir -p "${SCRATCH}/${test}/project"
    (
        cd "${SCRATCH}/${test}/project"
        export TMPDIR="${SCRATCH}/${test}" # the gate keeps the logs of what failed
        "${test}"
    ) > "${SCRATCH}/${test}/log" 2>&1 &
    test_of["${!}"]="${test}"
done
failed=0
while [[ "${#test_of[@]}" -gt 0 ]]; do
    finished=""
    result=0
    wait -n -p finished "${!test_of[@]}" || result="${?}"
    test="${test_of[${finished}]}"
    unset "test_of[${finished}]"
    if [[ "${result}" -eq 0 ]]; then
        echo "ok      ${test}"
    else
        echo "FAILED  ${test}"
        cat "${SCRATCH}/${test}/log"
        failed=$((failed + 1))
    fi
done
[[ "${failed}" -eq 0 ]] || {
    echo "${failed} of ${#tests[@]} tests failed"
    exit 1
}
echo "All ${#tests[@]} tests passed"
