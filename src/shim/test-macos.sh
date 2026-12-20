#!/bin/bash
# Run the copied arm64 bundle without a compiler or root. The same driver
# can exercise the probes and rate windows against a Linux test build.
set -euo pipefail
if [[ ${1:-} != --nice ]]; then
    exec /usr/bin/nice -n 10 /bin/bash "$0" --nice "$@"
fi
shift
if [[ $EUID == 0 || $# -gt 1 || ( $# == 1 && $1 != --probe && $1 != --rate ) ]]; then
    echo "Run without root: $0 [--probe|--rate]" >&2
    exit 2
fi
ulimit -c 0
umask 022
here=$(cd "$(dirname "$0")" && pwd -P)
bin=$here
scripts=$here
if [[ ! -x $bin/target ]]; then
    bin=$(cd "$here/../../zig-out" && pwd -P)
    scripts=$here/tests
    if [[ $(uname -s) == Darwin ]]; then bin=$bin/macos; fi
fi
if [[ $(uname -s) == Darwin ]]; then
    shim=$bin/libmlx-pack.dylib
    preload() { DYLD_INSERT_LIBRARIES="$shim" "$@"; }
else
    shim=$bin/libmlx-pack.so
    preload() { LD_PRELOAD="$shim" "$@"; }
fi
tmp=$(mktemp -d "${TMPDIR:-/tmp}/mlx-pack.XXXXXXXX")
cd "$tmp"
tmp=$(pwd -P)
cleanup() {
    local rc=$?
    trap - EXIT
    if [[ -n ${client:-} ]]; then
        kill "$client" 2>/dev/null || true
        wait "$client" 2>/dev/null || true
    fi
    if [[ -n ${pid:-} ]]; then
        if ((rc)); then kill "$pid" 2>/dev/null || true; else printf q >&6; fi
        wait "$pid" || true
    fi
    if ((rc)); then
        echo "FAIL file=$tmp driver exited $rc" >&2
        tail -40 "${MLX_PACK_LOG:-log}" >&2 || true
    fi
    cd /
    rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
trap 'echo "FAIL file=${BASH_SOURCE[0]} line=$LINENO command=$BASH_COMMAND" >&2' ERR

# macOS ships Bash 3, so use two FIFOs instead of coproc.
mkfifo commands replies
"$bin/target" <commands >replies &
pid=$!
exec 6>commands 7<replies
SERVER=(7 6)
read -r -t 10 port <&7
export MLX_PACK_CONFIG="$tmp/config" MLX_PACK_LOG="$tmp/log"
cat >config <<JSON
{"host":{"slot":5,"name":"reader-test"},"tree_root":"$tmp/tree",
 "targets":{"lib":{"subnqn":"nqn.2026-01.test:memory","paths":[{"traddr":"127.0.0.1","trsvcid":$port}]}},
 "packs":{"model":{"target":"lib","cache_dir":"$tmp/cache","placement":[
  {"glob":"local","mode":"local"},{"glob":"**","mode":"remote"}]}}}
JSON
mkdir -p source/nested/deep output cache
# Cut exact lengths from a regular file even if device reads are short.
dd if=/dev/urandom of=random bs=4096 count=1288 2>/dev/null
for item in weights:5271911 nested/deep/odd:17117 local:12951; do
    dd if=random of="source/${item%:*}" bs="${item#*:}" count=1 2>/dev/null
done
touch source/empty
"$bin/probe" marker
"$bin/library" format
"$bin/mlx-pack" sync
"$bin/probe" plain
preload "$bin/io" ranges
[[ $("$bin/library" pins 2>&1) == '0 '* ]]
echo 'ok call=std.Io.close(unpinned) errno=0 file=tree/lib/model/weights'
preload "$bin/probe" smoke
if [[ ${1:-} == --probe ]]; then exit 0; fi

printf pass >unrelated
chmod 0000 unrelated
preload "$bin/probe" full
preload "$bin/io"
cmp tree/lib/model/local source/local
echo 'ok call=walk/readFile/readStreaming errno=0 file=tree/lib/model'
MLX_PACK_CONFIG="$tmp/missing" preload "$bin/probe" disabled
mv tree/.mlx-pack-index saved
printf bad >tree/.mlx-pack-index
preload "$bin/probe" disabled
mv saved tree/.mlx-pack-index
preload "$bin/probe" unindexed
source "$scripts/driver.sh"
source "$scripts/rate.sh"
if [[ ${1:-} == --rate ]]; then exit 0; fi
source "$scripts/reconnect.sh"
source "$scripts/reload.sh"
echo 'ok call=reconnect/reload errno=0 file=tree/lib/model/weights'
