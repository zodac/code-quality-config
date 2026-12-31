# shellcheck shell=bash
# shellcheck disable=SC2153,SC2154  # FILES, HOST_USER, ESLINT_VERSION and ESLINT_PLUGINS are set by gate.sh
#
# ESLint with the shared TypeScript rules, on the npm packages that have TypeScript and a tsconfig.json, but no ESLint of their own.
#
# The rules use types, so the package's dependencies must be installed. That happens in the cache, once for each lock file: the project's own
# node_modules is neither used nor changed, as another step or an IDE may be using it.

add_step typescript "ESLint on the TypeScript of npm packages without their own" '*.ts' '*.tsx'
also_runs_for typescript '*package.json' '*package-lock.json' '*tsconfig.json'

# Installs npm packages into a directory of the cache, unless they are there: its name, then npm's arguments. Prints the directory.
# The files to install from, if any, are in the directory SOURCE.
install_once() {
    local name="${1}" parent temporary
    local -a DOCKER_ARGS=()
    shift
    parent="$(cache_dir packages)"
    if [[ ! -d "${parent}/${name}" ]]; then
        temporary="$(mktemp -d "${parent}/.${name}.XXXXXX")"
        [[ -z "${SOURCE:-}" ]] || cp "${SOURCE}/package.json" "${SOURCE}/package-lock.json" "${temporary}/"
        mkdir -p "${temporary}/node_modules"
        # shellcheck disable=SC2034  # used by run_image
        DOCKER_ARGS=(-u "${HOST_USER}" -e HOME=/tmp -v "${temporary}:/install" -w /install)
        run_image "${image}" npm "${@}" --ignore-scripts --no-audit --no-fund --loglevel=error >&2
        # Another run may have been faster
        mv -T "${temporary}" "${parent}/${name}" 2>/dev/null || rm -rf "${temporary}"
    fi
    echo "${parent}/${name}"
}

step_typescript() {
    local rules image tools packages dir file hash failed=0
    local -a DOCKER_ARGS=() files=() dirs=()
    rules="$(rules_for typescript typescript/eslint.config.mjs)"
    image="$(project_image node)"
    find_files '*tsconfig.json'
    dirs=("${FILES[@]%tsconfig.json}")
    for dir in "${dirs[@]}"; do
        dir="${dir:-./}"
        [[ -f "${dir}package.json" && -f "${dir}package-lock.json" ]] || continue
        jq -e '((.dependencies // {}) + (.devDependencies // {})) | has("eslint") | not' "${dir}package.json" >/dev/null || continue
        files=()
        for file in "${@}"; do
            [[ "./${file}" != "./${dir#./}"* ]] || files+=("${file#"${dir#./}"}")
        done
        [[ "${#files[@]}" -gt 0 ]] || continue
        echo "${dir} (${#files[@]} files)"
        hash="$(echo "${image} ${ESLINT_VERSION} ${ESLINT_PLUGINS[*]}" | sha256sum)"
        tools="$(install_once "eslint-${hash:0:16}" install "eslint@${ESLINT_VERSION}" "${ESLINT_PLUGINS[@]}")"
        hash="$(cat "${dir}package.json" "${dir}package-lock.json" | sha256sum || true)"
        packages="$(SOURCE="${dir}" install_once "${hash:0:16}" ci)"
        # On a copy, as its node_modules can't be added to the project. The rules' plugins are found in /node_modules
        # shellcheck disable=SC2034  # used by run_image
        DOCKER_ARGS=(-u "${HOST_USER}" -e HOME=/tmp --tmpfs /work:mode=1777 -v "${tools}/node_modules:/node_modules:ro"
            -v "${packages}/node_modules:/packages/node_modules:ro" -w "/repo/${dir}")
        # shellcheck disable=SC2016  # expanded in the container
        run_image "${image}" sh -c 'set -e
            rules="${1}"
            shift
            tar -cf - package.json tsconfig.json "${@}" | tar -xf - -C /work
            cp "/repo/${rules}" /work/eslint.config.mjs
            ln -s /packages/node_modules /work/node_modules
            cd /work
            exec node /node_modules/eslint/bin/eslint.js "${@}"' _ "${rules}" "${files[@]}" || failed=1
    done
    return "${failed}"
}
