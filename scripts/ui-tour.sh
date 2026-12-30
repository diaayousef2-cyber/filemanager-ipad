#!/bin/bash
# Submit the exact requested screen-tour selectors and download their actual matrix artifacts.
#    bash scripts/ui-tour.sh <area> <Class[/test],...> [tracked source path ...]
# DRY=1 stages and checks locally; no contacting GitHub, no owner data or physical iPad.
set -euo pipefail
cd "$(dirname "$0")/.."
exec python scripts/ui-tour.py "$@"
