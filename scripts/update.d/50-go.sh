# shellcheck shell=bash
# SC2310: a lookup that fails is handled where it is called, by leaving that version alone
# shellcheck disable=SC2310
#
# Go modules, direct and indirect, within their major (a new major of a Go module is another module). After 20-images.sh, as it runs in the
# version of Go that the project's Dockerfiles have by then. The `go` line of go.mod is the project's own choice: a newer one is reported.
set -euo pipefail
shopt -s inherit_errexit

add_update go "Go modules" '*go.mod'

update_go() {
    local file image before line name old new cache minor
    image="$(project_image golang -trixie)"
    cache="$(cache_dir go)"
    for file in "${@}"; do
        before="$(<"${file}")"
        # shellcheck disable=SC2154  # HOST_USER is set by common.sh
        docker run --rm --quiet -u "${HOST_USER}" -e HOME=/cache -e GOPATH=/cache/go -e GOCACHE=/cache/go-build -v "${cache}:/cache" \
            -v "${PWD}/$(dirname "${file}"):/src" -w /src "${image}" sh -c 'go get -u ./... && go mod tidy' >/dev/null
        while IFS= read -r line; do
            read -r name new _ <<< "${line#require }"
            old="$(awk -v name="${name}" '{ sub(/^require /, "") } $1 == name { print $2 }' <<< "${before}")"
            [[ -z "${old}" ]] || report "${name}" "${old}" "${new}"
        done < <(grep -P '^(require )?\s*[\w.-]+\.\w+/\S+ v[0-9]' "${file}" | grep -v '// indirect' || true)
        old="$(grep -oP '^go \K[0-9]+\.[0-9]+' "${file}")"
        minor="$(grep -oP '^golang:\K[0-9]+\.[0-9]+' <<< "${image}")"
        [[ "${old}" == "${minor}" ]] || note "${file}: its Go version can go from ${old} to ${minor}"
    done
}
