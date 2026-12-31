# shellcheck shell=bash
# The Debian packages of the project's sandbox. Its Dockerfile starts from ai-sandbox's own image, so ai-sandbox has the updater
# for it. After 10-submodules.sh, as the packages depend on the Debian release of that image.

add_update sandbox "The sandbox's Debian packages" 'ai-sandbox-configuration/Dockerfile'

update_sandbox() {
    if [[ ! -x ai-sandbox/sandbox.sh ]]; then
        warn "ai-sandbox is not checked out (git submodule update --init)"
        return 1
    fi
    ai-sandbox/sandbox.sh update-versions --project-only --packages-only
}
