# shellcheck shell=bash
# ------------------------------------------------------------------------------
# The Docker image of each shared linter. Pinned here only, so that every project runs the same version of a linter and
# of its rules: both arrive with the code-quality-config tag that the project is on.
#
# scripts/update.sh keeps them current (see IMAGE_FILES in code-quality-config-overrides/update.conf).
# ------------------------------------------------------------------------------

# shellcheck disable=SC2034  # used by the scripts that source this file
declare -gA IMAGES=(
    [actionlint]="rhysd/actionlint:1.7.12"
    [hadolint]="hadolint/hadolint:v2.17.0"
    [markdownlint]="davidanson/markdownlint-cli2:v0.25.0"
    [ruff]="ghcr.io/astral-sh/ruff:0.17.6"
    [shellcheck]="koalaman/shellcheck:v0.12.0"
)
