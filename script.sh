#!/usr/bin/env bash
#
# script.sh - waydroid-toolkit entrypoint (WIP stub).
#
# The toolkit is still being organized into modules. Install functionality
# currently lives in scripts/install-waydroid.sh; this entrypoint will route
# to the modular scripts once they are ready.
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

printf 'waydroid-toolkit entrypoint is a work in progress (WIP).\n'
printf 'Use the installer directly for now:\n'
printf '  %s/scripts/install-waydroid.sh --check-only\n' "$SCRIPT_DIR"
printf '  %s/scripts/install-waydroid.sh\n' "$SCRIPT_DIR"
