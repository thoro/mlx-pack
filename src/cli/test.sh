#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
src/shim/build.sh cli-tests
zig=${ZIG:-zig}
# Exercise runtime dispatch even when native tests enable SHA2 at compile time.
"$zig" test src/lib/sha256.zig -lc -target "$(uname -m)-linux-gnu.2.35" -O ReleaseSafe
"$zig" cc -target "$(uname -m)-linux-gnu.2.35" -shared -fPIC -O2 -Wall -Wextra -Werror \
    src/cli/tests/stall.c -o zig-out/stall.so
python3 -Bu src/cli/tests/offload.py
python3 -u src/cli/tests/cli.py
