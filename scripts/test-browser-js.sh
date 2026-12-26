#!/bin/bash
# Seeded fuzz of the browser's bundled JavaScript (App/Browser/Reader.js and App/Browser/Scripts/*.js) under jsdom.
#   bash scripts/test-browser-js.sh [seed] [cases]
# Needs Node 20+ on PATH; jsdom is installed once into .tools/node-shield (shared with the shield fuzz).
set -euo pipefail
cd "$(dirname "$0")/.."
command -v node >/dev/null || { echo "node is not on PATH" >&2; exit 2; }
if [ ! -d .tools/node-shield/node_modules/jsdom ]; then
  mkdir -p .tools/node-shield
  (cd .tools/node-shield && { [ -f package.json ] || echo '{"private":true}' > package.json; } && npm install --no-audit --no-fund jsdom@26)
fi
node Tests/Browser/appearance-check.mjs
node Tests/Browser/reader-fuzz.mjs "${1:-0x5eed2026}" "${2:-600}"
node Tests/Browser/media-fuzz.mjs "${1:-0x5eed2026}" "${3:-300}"
node Tests/Browser/player-check.mjs "${1:-0x5eed2026}"
node Tests/Browser/pagination-fuzz.mjs "${1:-0x5eed2026}" "${4:-300}"
node Tests/Browser/translation-fuzz.mjs "${1:-0x5eed2026}" "${5:-300}"
node Tests/Browser/passkey-check.mjs
node Tests/Browser/vault-storage-check.mjs
node Tests/Browser/draft-check.mjs
node Tests/Browser/reading-capture-check.mjs
node Tests/Browser/media-cost.mjs
