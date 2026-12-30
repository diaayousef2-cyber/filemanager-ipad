#!/bin/bash
# Seeded fuzz of the browser shield's bundled JavaScript (App/Shield/Scripts) under jsdom.
#   bash scripts/test-shield-js.sh [seed] [cases]
# Needs Node 20+ on PATH; jsdom is installed once into .tools/node-shield (ignored by git).
set -euo pipefail
cd "$(dirname "$0")/.."
command -v node >/dev/null || { echo "node is not on PATH" >&2; exit 2; }
if [ ! -d .tools/node-shield/node_modules/jsdom ]; then
  mkdir -p .tools/node-shield
  (cd .tools/node-shield && { [ -f package.json ] || echo '{"private":true}' > package.json; } && npm install --no-audit --no-fund jsdom@26)
fi
node Tests/Shield/shield-fuzz.mjs "${1:-0x5eed2026}" "${2:-400}"
# How many ad-blocker detectors see the shield (headless Edge or Chrome; skips itself without one).
node Tests/Shield/detectors.mjs
