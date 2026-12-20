#!/usr/bin/env bash
# Default fixtures keep the namespace, sources, cache and copies under 2 GiB.
set -euo pipefail
cd "$(dirname "$0")/../.."
export MLX_PACK_TEST_BIG_MIB=${MLX_PACK_TEST_BIG_MIB:-256}
export MLX_PACK_TEST_LOCAL_MIB=${MLX_PACK_TEST_LOCAL_MIB:-64}
export MLX_PACK_TEST_PARTIAL_MIB=${MLX_PACK_TEST_PARTIAL_MIB:-64}
nice -n 10 src/shim/build.sh macos cli-tests
nice -n 10 python3 -Bu src/cli/tests/offload.py
nice -n 10 python3 -u src/cli/tests/cli.py
