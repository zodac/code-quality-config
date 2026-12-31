# shellcheck shell=bash
# Every Go module: formatting, go.mod, go vet and golangci-lint, and the known vulnerabilities in the code that it really calls.
# Its tests are for a step of the project's own (`go:test`), as most need more than Go.
#
# shellcheck disable=SC2154  # FILES, GO_FLAGS and HOST_USER are set by gate.sh
#
# Go is the version in the project's Dockerfiles. GO_FLAGS in gate.conf has its build tags, if it needs any.

add_step go:lint "gofmt, go vet and golangci-lint on the Go modules" '*go.mod'
add_step go:vuln "govulncheck on the Go modules" '*go.mod'
also_runs_for go:lint '*.go' '*go.sum'
also_runs_for go:vuln '*.go' '*go.sum'

# Runs a command in the directory of each module, as the current user, with Go's caches kept between runs: the image, then the command
in_go_modules() {
    local image="${1}" cache module
    local -a DOCKER_ARGS=() modules=()
    shift
    find_files '*go.mod'
    modules=("${FILES[@]}")
    cache="$(cache_dir go)"
    for module in "${modules[@]}"; do
        # shellcheck disable=SC2034  # used by run_image
        DOCKER_ARGS=(-u "${HOST_USER}" -e HOME=/cache -e GOPATH=/cache/go -e GOCACHE=/cache/go-build -e GOLANGCI_LINT_CACHE=/cache/golangci-lint
            -e "GOFLAGS=-buildvcs=false ${GO_FLAGS}" -v "${cache}:/cache" -w "/repo/$(dirname "${module}")")
        run_image "${image}" "${@}"
    done
}

step_go_lint() {
    local image rules
    image="$(project_image golang -trixie)"
    rules="$(rules_for go:lint go/.golangci.yml)"
    # shellcheck disable=SC2016  # expanded by the container's shell
    in_go_modules "${image}" bash -euc '
        unformatted="$(gofmt -l .)"
        if [ -n "${unformatted}" ]; then echo "Not gofmt-ed:"; echo "${unformatted}"; exit 1; fi
        go mod tidy -diff
        go vet ./...'
    in_go_modules golangci-lint golangci-lint run --config "/repo/${rules}" ./...
}

step_go_vuln() {
    local image
    image="$(project_image golang -trixie)"
    # shellcheck disable=SC2154  # in lib/images.sh
    in_go_modules "${image}" go run "golang.org/x/vuln/cmd/govulncheck@${GOVULNCHECK_VERSION}" ./...
}
