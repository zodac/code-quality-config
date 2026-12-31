#!/bin/bash
# Runs the gate on this repository itself: every linter that applies, and the tests of the scripts. See scripts/README.md.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
exec scripts/gate.sh "${@}"
