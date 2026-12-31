# shellcheck shell=bash
# shellcheck disable=SC2153,SC2154  # FILES, HOST_USER and ESLINT_VERSION are set by gate.sh
#
# ESLint, on every JavaScript file. Not on those of an npm package that has an ESLint of its own, with its own plugins, or whose .js files are
# ES modules ("type": "module"): the shared rules read those as scripts.
# ESLint's own configuration files are left out: their style is whatever its documentation has.

add_step javascript "ESLint on the JavaScript files" '*.js' '*.mjs' '*.cjs' ':(exclude)*eslint.config.*'

step_javascript() {
    local rules image cache lock file
    local -a DOCKER_ARGS=() files=() packages=()
    rules="$(rules_for javascript javascript/eslint.config.cjs)"
    find_files '*package.json'
    for file in "${FILES[@]}"; do
        jq -e '((.dependencies // {}) + (.devDependencies // {}) | has("eslint")) or .type == "module"' "${file}" >/dev/null || continue
        packages+=("${file%package.json}")
    done
    for file in "${@}"; do
        for lock in "${packages[@]}"; do
            [[ "${file}" != "${lock}"* ]] || continue 2
        done
        files+=("${file}")
    done
    if [[ "${#files[@]}" -eq 0 ]]; then
        echo "Every file is part of an npm package with an ESLint of its own"
        return 0
    fi
    image="$(project_image node)"
    cache="$(cache_dir npm)"
    # shellcheck disable=SC2034  # used by run_image
    DOCKER_ARGS=(-u "${HOST_USER}" -e HOME=/tmp -e npm_config_cache=/npm -v "${cache}:/npm")
    run_image "${image}" npx --yes "eslint@${ESLINT_VERSION}" --config "${rules}" "${files[@]}"
}
