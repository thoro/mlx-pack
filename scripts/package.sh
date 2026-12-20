#!/usr/bin/env bash
# Build release archives: scripts/package.sh [macos|linux-arm64|linux-amd64]...
# Writes dist/mlx-pack-VERSION-PLATFORM.tar.gz and dist/SHA256SUMS.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(sed -n 's/^const version = "\(.*\)";$/\1/p' src/cli/main.zig)
[[ -n $version ]]
(( $# )) || set -- macos linux-arm64 linux-amd64
mkdir -p dist
for platform in "$@"; do
    label=$platform suffix=so
    if [[ $platform == macos ]]; then label=macos-arm64 suffix=dylib; fi
    name=mlx-pack-$version-$label
    build=zig-out/release/$label
    rm -rf "dist/$name"
    mkdir -p "dist/$name/bin" "dist/$name/lib"
    STRIP=1 OUT=$build src/shim/build.sh "$platform"
    cp "$build/mlx-pack" "dist/$name/bin/"
    cp "$build/libmlx-pack.$suffix" "dist/$name/lib/"
    cp LICENSE docs/INSTALL.md "dist/$name/"
    chmod 755 "dist/$name" "dist/$name"/{bin,lib} "dist/$name"/{bin,lib}/*
    chmod 644 "dist/$name"/{LICENSE,INSTALL.md}
    if [[ $(uname -s) == Darwin ]]; then
        COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname root -C dist -czf "dist/$name.tar.gz" "$name"
    else
        tar --owner=root:0 --group=root:0 --sort=name -C dist -czf "dist/$name.tar.gz" "$name"
    fi
    rm -r "dist/$name"
done
cd dist
if command -v sha256sum > /dev/null; then sha256sum -- *.tar.gz > SHA256SUMS; else shasum -a 256 -- *.tar.gz > SHA256SUMS; fi
cat SHA256SUMS
