#!/bin/bash
# Updates every version pinned in this repository, the linters' images in scripts/lib/images.sh included. See scripts/README.md.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
exec scripts/update.sh "${@}"
