# shellcheck shell=bash
# ------------------------------------------------------------------------------
# The Docker image of each shared linter, and of the languages for projects whose Dockerfiles have none. Pinned here only, so that
# every project runs the same version of a linter and of its rules: both arrive with the code-quality-config tag that the project is on.
#
# scripts/update.sh keeps them current (see IMAGE_FILES in code-quality-config-overrides/update.conf).
# ------------------------------------------------------------------------------

# shellcheck disable=SC2034  # used by the scripts that source this file
declare -gA IMAGES=(
    [actionlint]="rhysd/actionlint:1.7.12"
    [golang]="golang:1.27.5-trixie"
    [golangci-lint]="golangci/golangci-lint:v2.16.0"
    [grype]="anchore/grype:v0.124.0"
    [hadolint]="hadolint/hadolint:v2.20.0"
    [markdownlint]="davidanson/markdownlint-cli2:v0.25.0"
    [node]="node:26.15.1-alpine"
    [ruff]="ghcr.io/astral-sh/ruff:0.17.8"
    [shellcheck]="koalaman/shellcheck:v0.12.0"
)

# Tools that have no image of their own. Kept current by code-quality-config-overrides/update.d/50-tools.sh
# shellcheck disable=SC2034  # used by the scripts that source this file
GOVULNCHECK_VERSION="v1.11.0"
# shellcheck disable=SC2034
ESLINT_VERSION="10.17.0"
# What the shared TypeScript rules need besides ESLint
# shellcheck disable=SC2034
declare -ga ESLINT_PLUGINS=(
    "@eslint/js@10.0.1"
    "@typescript-eslint/eslint-plugin@8.79.0"
    "@typescript-eslint/parser@8.79.0"
    "globals@17.15.1"
    "typescript@6.0.3" # the newest that @typescript-eslint supports
)
