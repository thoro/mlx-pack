#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
bin=$PWD/zig-out
src/shim/build.sh tests
tmp=$(mktemp -d)
cd "$tmp"
umask 022
cleanup() {
    if [[ -n ${client:-} ]]; then
        kill "$client" 2>/dev/null || true
        wait "$client" 2>/dev/null || true
    fi
    if [[ -n ${pid:-} ]]; then
        printf q >&"${SERVER[1]}" || true
        wait "$pid" || true
    fi
    rm -r -- "$tmp"
}
trap cleanup EXIT
mkdir -p source/nested/deep cache
head -c 5271911 /dev/urandom > source/weights
head -c 17117 /dev/urandom > source/nested/deep/odd
head -c 12951 /dev/urandom > source/local
touch source/empty
coproc SERVER { exec "$bin/target"; }
pid=$SERVER_PID
read -r port <&"${SERVER[0]}"
export MLX_PACK_CONFIG="$tmp/config" MLX_PACK_LOG="$tmp/log"
cat > config <<JSON
{"host":{"slot":5,"name":"reader"},"tree_root":"$tmp/tree",
 "local_reserve_gib":1000000,"targets":{"lib":{"subnqn":"nqn.2026-01.test:memory","paths":[{"traddr":"127.0.0.1","trsvcid":$port}]}},
 "packs":{"model":{"target":"lib","cache_dir":"$tmp/cache","placement":[
  {"glob":"local","mode":"local"},{"glob":"empty","mode":"prefer-local"},{"glob":"**","mode":"remote"}]}}}
JSON
"$bin/library" format
restricted=()
if [[ $EUID == 0 ]]; then
    chown 65534:65534 "$tmp" cache
    restricted=(setpriv --reuid=65534 --regid=65534 --clear-groups --no-new-privs)
fi
# Even an unprivileged sync user must be able to publish the marker.
"${restricted[@]}" "$bin/mlx-pack" sync
model=tree/lib/model
cmp "$model/local" source/local
for file in weights nested/deep/odd empty; do
    [[ $(stat -c %s "$model/$file") == "$(stat -c %s "source/$file")" ]]
    [[ $(stat -c %a:%b "$model/$file") == 1000:0 ]]
done
printf damaged > "$model/local"
"$bin/mlx-pack" sync
cmp "$model/local" source/local
[[ $(stat -c %a:%b "$model/weights") == 1000:0 ]]
mkdir ro
if "${restricted[@]}" unshare --user --map-root-user --mount true 2>/dev/null; then
    "${restricted[@]}" unshare --user --map-root-user --mount bash -ec '
        mount -o bind,ro tree ro
        [[ $(findmnt -no VFS-OPTIONS -T ro) == ro* ]]
        [[ $(stat -c %a:%d:%i ro/lib/model/weights) == "1000:$(stat -c %d:%i tree/lib/model/weights)" ]]
        umount ro'
    echo 'Read-only bind preserved the marker, device and inode'
else
    echo 'Skipping read-only bind test (private mount namespace unavailable)' >&2
fi
shim=$bin/libmlx-pack.so
preload() { env LD_PRELOAD="$shim" "$@"; }
printf pass > unrelated
chmod 0000 unrelated
recovery_tests() {
    source "$bin/../src/shim/tests/driver.sh"
    if [[ $1 != reload ]]; then source "$bin/../src/shim/tests/reconnect.sh"; fi
    if [[ $1 != reconnect ]]; then source "$bin/../src/shim/tests/reload.sh"; fi
}
if [[ ${1:-} == reconnect || ${1:-} == reload ]]; then
    recovery_tests "$1"
    exit 0
fi
if [[ ${1:-} == bench ]]; then
    for i in {1..7}; do
        if ((i%2)); then
            "$bin/library" bench-direct
            preload "$bin/library" bench-shim
        else
            preload "$bin/library" bench-shim
            "$bin/library" bench-direct
        fi
        "$bin/overhead" plain
        preload "$bin/overhead" shim
    done
    exit 0
fi
"${restricted[@]}" env LD_PRELOAD="$shim" "$bin/calls" lazy
preload "$bin/large-tls"
echo "Preload read with 3 MiB of static TLS passed"
touch unindexed
chmod 1000 unindexed
preload "$bin/calls" unindexed 2>early.log
[[ $(grep -c 'placeholder open after fork' early.log) == 1 ]]
[[ $(grep -c 'placeholder absent from reader index' log) == 1 ]]
preload "$bin/io"
preload "$bin/calls"
grep -q 'mmap.*local.*lib/model/weights' log
grep -q 'read after fork: lib/model/weights' log
[[ $(grep -c 'placeholder open after fork' log) == 1 ]]
[[ $("$bin/library" pins 2>&1) == "0 "* ]]
echo 'Zig and glibc ABI checks passed'

disabled() {
    MLX_PACK_CONFIG="$1" MLX_PACK_LOG="$tmp/disabled.log" preload "$bin/calls" disabled
    [[ $(wc -l < disabled.log) == 1 ]]
    grep -q "preload disabled: ${2:-}" disabled.log
    unlink disabled.log
}
printf '{' > invalid
disabled "$tmp/missing"
disabled "$tmp/invalid"
shim="$bin/no-fork.so:$shim" disabled "$tmp/config" 'cannot register fork handlers'
MLX_PACK_CONFIG="$tmp/$model/weights" MLX_PACK_LOG="$tmp/internal.log" preload "$bin/calls" disabled
[[ $(grep -c 'internal placeholder open refused' internal.log) == 1 ]]
[[ $(grep -c 'preload disabled' internal.log) == 1 ]]
sed 's/"trsvcid":[0-9]*/"trsvcid":1/' config > offline
sed 's/"targets":{"lib":\(.*\)},$/"targets":{"other":\1,"lib":\1},/' config > duplicate
disabled "$tmp/duplicate" DuplicateLibrary
if MLX_PACK_CONFIG="$tmp/offline" "$bin/mlx-pack" sync 2>/dev/null; then exit 1; fi
mv tree/.mlx-pack-index saved
disabled "$tmp/config"
printf 'corrupt' > tree/.mlx-pack-index
disabled "$tmp/config"
mv saved tree/.mlx-pack-index
preload "$bin/io"
echo 'Failure handling and preservation of the live tree passed'

hold() {
    env LD_PRELOAD="$shim" "$bin/calls" "$1" &
    client=$!
    for _ in {1..500}; do
        if [[ -f ready ]]; then return; fi
        sleep 0.02
    done
    echo "Reader did not become ready" >&2
    exit 1
}
resume() {
    touch resume
    wait "$client"
    unset client
    unlink ready
    unlink resume
}
hold lost
printf d >&"${SERVER[1]}"
sleep 0.1
resume
grep -q 'session lost' log
grep -q 'validated' log
hold pinned
disabled "$tmp/config" 'host.slot already in use'
cp config other-config
disabled "$tmp/other-config" 'host.slot already in use'
# A writer from another config can pick the reader's slot as its sync_slot.
sed 's/"slot":5/"slot":6,"sync_slot":5/' config > collide
if MLX_PACK_CONFIG="$tmp/collide" "$bin/mlx-pack" gc lib 2>collide.log; then exit 1; fi
grep -q 'host.sync_slot 5' collide.log
# Different host names in a shared network namespace may use the same
# number on distinct libraries. Stop at confirmation before touching storage.
sed 's/"name":"[^"]*"/"name":"b"/' collide > separate
if MLX_PACK_CONFIG="$tmp/separate" "$bin/mlx-pack" format lib --confirm wrong 2>separate.log; then exit 1; fi
grep -q 'SubnqnConfirmationMismatch' separate.log

# Both processes see $tmp/config. Only the second reader sees the bind.
sed 's/"slot":5/"slot":6/' config > other-slot
if "${restricted[@]}" unshare --user --map-root-user --mount true 2>/dev/null; then
    "${restricted[@]}" unshare --user --map-root-user --mount bash -ec '
        mount --bind other-slot "$MLX_PACK_CONFIG"
        exec env LD_PRELOAD="$1" "$2/io"' _ "$shim" "$bin"
    echo 'Readers sharing a config path across mounts used independent slots'
else
    echo 'Skipping config bind test (private mount namespace unavailable)' >&2
fi
echo 'Host and slot collision checks passed'
read -r pins beat < <("$bin/library" pins 2>&1)
[[ $pins == 1 ]]
old=$(stat -c %i "$model/weights")
head -c 5271911 /dev/urandom > replacement
mv replacement source/weights
"$bin/library" replace
"$bin/mlx-pack" sync
test -e tree/lib/new/weights
[[ $(stat -c %i "$model/weights") != "$old" ]]
[[ $(stat -c %i .tree.mlx-pack/tree-*/lib/model/weights) == "$old" ]]
[[ $("$bin/library" gc 2>&1) == 1 ]]
# The production interval is 30 s. Observe renewal after replacement.
sleep 31
read -r pins renewed < <("$bin/library" pins 2>&1)
[[ $pins == 1 && $renewed -gt $beat ]]
resume
[[ $("$bin/library" pins 2>&1) == "0 "* ]]
[[ $("$bin/library" gc 2>&1) == 0 ]]
preload "$bin/io"
"$bin/library" remove
"$bin/mlx-pack" sync
test ! -e "$model"
if compgen -G '.tree.mlx-pack/tree-*' >/dev/null; then exit 1; fi
echo 'Lost connection, pins, renewal, replacement, collection and removal passed'
recovery_tests all
