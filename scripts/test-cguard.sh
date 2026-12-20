#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .test-results
"${CC:-clang}" -std=c11 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
  -I Packages/FileManagerCore/Sources/CGuard/include \
  Packages/FileManagerCore/Sources/CGuard/CGuard.c Tests/CGuardFuzz.c \
  -o .test-results/cguard-fuzz
.test-results/cguard-fuzz
