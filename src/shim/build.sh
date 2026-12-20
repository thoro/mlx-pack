#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
# Usage: src/shim/build.sh [macos|linux-arm64|linux-amd64] [tests|cli-tests]
# The default is this host. ZIG names the compiler if it is not on PATH.
# STRIP=1 builds without debug information.
# OUT replaces zig-out, for example to keep one directory per platform.
zig=${ZIG:-zig}
case "$(uname -s) $(uname -m)" in
    Darwin*) target=aarch64-macos ;;
    *x86_64) target=x86_64-linux-gnu.2.35 ;;
    *) target=aarch64-linux-gnu.2.35 ;;
esac
if [[ $("$zig" version) != 0.17.1 ]]; then
    echo "Use Zig 0.17.1" >&2
    exit 1
fi
case ${1:-} in
    macos) target=aarch64-macos; shift ;;
    linux-arm64) target=aarch64-linux-gnu.2.35; shift ;;
    linux-amd64) target=x86_64-linux-gnu.2.35; shift ;;
esac
opts=(-target "$target" -O ReleaseSafe)
# STRIP=1 leaves out debug information, which names the build directory.
if [[ ${STRIP:-} == 1 ]]; then opts+=(-fstrip); fi
os=linux
suffix=so
out=${OUT:-zig-out}
if [[ $target == aarch64-macos ]]; then
    os=macos
    suffix=dylib
    if [[ ${1:-} == tests ]]; then out=$out/macos; fi
fi
mkdir -p "$out"
platform=(--dep pack "${opts[@]}" -Mplatform=src/shim/"$os".zig)
modules=(--dep lib --dep nvme "${opts[@]}" -Mpack=src/shim/pack.zig
         "${opts[@]}" -Mlib=src/lib/all.zig "${opts[@]}" -Mnvme=src/nvme/blockdev.zig)
"$zig" build-exe -lc "${opts[@]}" --dep pack --dep platform -Mroot=src/cli/main.zig \
    "${platform[@]}" "${modules[@]}" -femit-bin="$out/mlx-pack"
if [[ ${1:-} == cli-tests ]]; then
    if [[ $os == macos ]]; then
        "$zig" cc -target "$target" -dynamiclib -O2 -Wall -Wextra -Werror \
            src/cli/tests/nocache.c -o "$out/nocache.dylib"
    fi
    "$zig" build-exe -lc "${opts[@]}" --dep emu --dep disk -Mroot=src/cli/tests/target.zig \
        "${opts[@]}" -Memu=src/nvme/emu_target.zig "${opts[@]}" -Mdisk=src/lib/format.zig -femit-bin="$out/cli-target"
fi
"$zig" build-lib -dynamic -lc "${opts[@]}" -cflags -U_FORTIFY_SOURCE -Wall -Wextra -Werror -- \
    src/shim/preload.c --dep pack --dep platform -Mroot=src/shim/reader.zig \
    "${platform[@]}" "${modules[@]}" -femit-bin="$out/libmlx-pack.$suffix"
if [[ ${1:-} == tests ]]; then
    cc=("$zig" cc -target "$target" -Wall -Wextra -Werror)
    if [[ $os == linux ]]; then
        "${cc[@]}" -shared -fPIC src/shim/tests/no-fork.c -o "$out/no-fork.so"
        "${cc[@]}" -O2 src/shim/tests/overhead.c -o "$out/overhead"
        "${cc[@]}" -O2 src/shim/tests/large-tls.c -o "$out/large-tls"
        "${cc[@]}" -O2 -D_FORTIFY_SOURCE=2 src/shim/tests/calls.c -o "$out/calls"
    fi
    "${cc[@]}" -O2 src/shim/tests/probe.c -o "$out/probe"
    "${cc[@]}" -O2 src/shim/tests/reconnect.c -o "$out/reconnect"
    "$zig" build-exe -lc "${opts[@]}" src/shim/tests/io.zig -femit-bin="$out/io"
    "$zig" build-exe -lc "${opts[@]}" --dep emu -Mroot=src/shim/tests/target.zig "${opts[@]}" -Memu=src/nvme/emu_target.zig -femit-bin="$out/target"
    "$zig" build-exe -lc "${opts[@]}" --dep pack -Mroot=src/shim/tests/library.zig "${modules[@]}" -femit-bin="$out/library"
    if [[ $os == macos ]]; then
        cp src/shim/test-macos.sh src/shim/tests/{driver,reconnect,reload,rate}.sh "$out/"
    fi
fi
