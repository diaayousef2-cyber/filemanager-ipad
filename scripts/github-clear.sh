#!/bin/bash
# Preview eligible unfinished public-repo workflows. --apply cancels that snapshot; --include-benches explicitly opts in.
set -euo pipefail
cd "$(dirname "$0")/.."
exec python scripts/github-clear.py "$@"
