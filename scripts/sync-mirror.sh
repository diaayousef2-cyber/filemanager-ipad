#!/bin/bash
# Compatibility entry point for compile-only branches. Commit the reviewed
# source first; no untracked files or private worktree history may be published.
#   bash scripts/sync-mirror.sh <branch> "message"
set -euo pipefail
cd "$(dirname "$0")/.."
branch=$1; message=$2
exec bash scripts/sync-commit.sh "$message" "$branch"
