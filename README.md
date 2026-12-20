# mlx-pack

Read model packs for [mlx-serve](https://github.com/ddalcu/mlx-serve) straight from shared NVMe namespaces over NVMe/TCP. The storage namespace needs no filesystem, kernel initiator or driver. Use the CLI to copy ordinary files or publish a directory for the preload reader on Linux with glibc or arm64 macOS.

**Early release.** It has run against a Linux `nvmet` target, and mlx-serve has loaded models through the preload library on arm64 Linux and on arm64 macOS with the same output as from local files. The amd64 Linux build has only been tested against the repository emulator under CPU emulation. Its reconnect tests have not run there.

## Parts

| Path | What | State |
|---|---|---|
| `src/blockdev.zig` | The block-device contract between the two parts below | done |
| `src/nvme/` | User-space NVMe/TCP host: connect, identify, read, write, flush, several queues, batch reads, discovery, ANA, reconnect through a path list. Includes an in-process test target. | done |
| `src/lib/` | A library of packs on one namespace: A/B superblocks, pack table, host slots, writer lease, upload / rm / gc, config file, per-file placement (local, remote, prefer-local), local cache | done |
| `src/shim/` | `LD_PRELOAD` and `DYLD_INSERT_LIBRARIES` readers for remote pack files | done |
| `src/cli/` | `discover`, `format`, `hash`, `upload`, `get`, `list`, `ls`, `status`, `verify`, `rm`, `gc` and `sync` | done |
| `mlx-pack serve` | Read-only NVMe/TCP target that serves a host's local packs to its peers | planned |

Design: [docs/design.md](docs/design.md).

## Install a release

Download the archive for your platform and `SHA256SUMS` from the [releases page](https://github.com/thoro/mlx-pack/releases).

| Archive | For |
|---|---|
| `mlx-pack-0.1.0-macos-arm64.tar.gz` | macOS 15 or later on Apple Silicon |
| `mlx-pack-0.1.0-linux-arm64.tar.gz` | arm64 Linux with glibc 2.35 or later |
| `mlx-pack-0.1.0-linux-amd64.tar.gz` | amd64 Linux with glibc 2.35 or later |

```sh
shasum -a 256 -c SHA256SUMS --ignore-missing
tar -xzf mlx-pack-0.1.0-macos-arm64.tar.gz
mlx-pack-0.1.0-macos-arm64/bin/mlx-pack version
```

Each archive holds `bin/mlx-pack` and the preload library in `lib/`. The macOS files are ad hoc signed and not notarized. If a browser downloaded the archive, clear the quarantine flag with `xattr -dr com.apple.quarantine mlx-pack-0.1.0-macos-arm64`.

## Build and test

Zig 0.17.1 (the version mlx-serve pins):

```sh
zig test src/nvme/all.zig -lc
zig test src/lib/all.zig -lc
zig build-exe src/nvme/bench.zig -lc -O ReleaseFast   # loopback benchmark against the test target
```

On amd64, add `-fllvm` to the `src/lib` tests. Zig's own debug backend rejects the CRC32 instruction there. `src/shim/build.sh` already builds with LLVM.

## Copy a pack to local disk

Run `src/shim/build.sh` with Zig 0.17.1 on PATH, or set `ZIG` to its executable. It writes `zig-out/mlx-pack` and the preload library for this host. Add `macos`, `linux-arm64` or `linux-amd64` to cross-compile. `scripts/package.sh` builds the release archives. On a Mac, `src/cli/test-macos.sh` runs the CLI tests with Python 3 and 2 GiB free for the default emulator fixtures. It needs no root privileges.

Set `MLX_PACK_CONFIG` to a [config](docs/design.md#placement-and-config) with a host identity, unique slots and the library target. A local copy works independently of cache placement and needs no preload library.

```sh
export MLX_PACK_CONFIG=/etc/mlx-pack.json
zig-out/mlx-pack get model ./local --target lib1
zig-out/mlx-pack get model ./metadata --file config.json --file nested/index --json
```

`get` pins one version for the whole copy, checks free space first and keeps pack-relative paths. It refuses unsafe paths and symlinks below the chosen destination. Each file is verified with CRC32C, synced and renamed atomically, then its directory is synced. Rerun after interruption to skip files with matching size and checksum. Use `--force` to replace differing regular files. Unrelated files stay in place. See [copy guarantees](docs/design.md#local-copies) for details.

## Offload a folder from a busy host

Keep the source unchanged and the checksum list outside it. Choose a rate that leaves room for serving traffic. With the CLI built and `MLX_PACK_CONFIG` set as above, run these steps in order.

```sh
zig-out/mlx-pack hash /models/model --max-rate 500 > model.sha256 &&
zig-out/mlx-pack upload lib1 model /models/model --max-rate 500 --sha256-list model.sha256 &&
zig-out/mlx-pack verify model --target lib1 --sha256 --against model.sha256 --max-rate 500
```

1. **Hash** records every regular file by relative path. Hash and upload request direct reads on Linux and disable caching for source descriptors on macOS.
2. **Upload** checks the source against that list while streaming. It flushes and checks the namespace copy by CRC32C before publishing. The rate covers source reads, writes and readback together.
3. **Verify** pins one generation and reads all its bytes back from the namespace. Success requires matching SHA-256 and CRC32C for every file and an exact match of the path sets.

**Only delete the local folder after all three commands succeed.** Confirm the verified generation is the one you intend to retain and keep it protected from replacement or removal. Save the list for future verification. The CLI never deletes the source. See [offload guarantees](docs/design.md#offloading-a-folder).

## Publish build outputs to a registry

Dedicate one library to each registry. For about 300 builds with 2,000 files each, start with `--table-mib 64`. **Format destroys data.** Run it once on an exclusively owned, unused namespace after checking the target and subsystem name.

```sh
zig-out/mlx-pack format lib1 --confirm nqn.2014-08.org.example:packs --table-mib 64
```

Give each build a unique key and use `--create-only` for every publisher. Create the checksum list in a private working directory outside the build folder. Share it through a trusted channel only after the upload succeeds.

```sh
zig-out/mlx-pack hash ./build > build-42.sha256 &&
zig-out/mlx-pack upload lib1 build-42 ./build --create-only --sha256-list build-42.sha256
```

If the key is sealed, upload exits 1 and reports `PackExists` on stderr before any payload write. A racing writer can also lose the lease election with `LeaseBusy`. Plain upload still replaces, and `rm` makes a key available again. Limit who can run these commands to preserve immutable builds.

Retrieve into a fresh directory and check the local files, or verify the stored pack directly.

```sh
zig-out/mlx-pack get build-42 ./out --target lib1 &&
(cd out && sha256sum -c ../build-42.sha256)

zig-out/mlx-pack verify build-42 --target lib1 --sha256 --against build-42.sha256
```

Monitor `table_used_bytes` against `table_bytes` with `zig-out/mlx-pack status lib1 --json`. At the measured size of 163,703 bytes per version, the default 16 MiB fits 102 versions, 64 MiB fits 409 and 256 MiB fits 1,639. Allow room for longer paths and retained versions. See [table sizing](docs/design.md#registry-table-sizing) before formatting.

## Preload reader

Set the tree root, host slots, targets and placement in the [example config](docs/design.md#placement-and-config). Reserve a distinct reader and sync slot per deployment. Use a private cache and a dedicated tree. Always place memory-mapped files locally.

```sh
src/shim/build.sh
export MLX_PACK_CONFIG=/etc/mlx-pack.json
zig-out/mlx-pack sync
LD_PRELOAD="$PWD/zig-out/libmlx-pack.so" mlx-serve --model-dir /srv/mlx/tree/lib1
```

**On Linux, re-run sync before upgrading from mode-0000 placeholders.** Linux sync marks each remote file with mode `01000`. Mount the published tree read-only and restart the server to adopt it. Intercepted opens fail closed even for root. A raw syscall or a loader that bypasses preload can still read sparse zeros with DAC override. Keep files used by those readers local.

On **arm64 macOS**, run sync as the unprivileged tree owner. Use a private volume that honors permissions, BSD flags and atomic directory swaps. Remote files have the right length, mode `0000` and `UF_NODUMP`. Opening one for reading without the library must fail with `EACCES`. Launch an ad hoc signed, non-hardened executable directly. SIP-protected system programs strip `DYLD_*`.

```sh
export MLX_PACK_CONFIG="$HOME/pack.json"
zig-out/mlx-pack sync
DYLD_INSERT_LIBRARIES="$PWD/zig-out/libmlx-pack.dylib" ./reader
```

The Darwin hooks cover open/openat, scalar and vector reads including positional reads, lseek, fstat, fcntl, dup/dup2, close (including `close$NOCANCEL`), fopen and mmap. Directory listing and path stats are native. Use local placement for mapping, private loaders or streams requiring fileno. Restart to adopt a new tree.

Set `host.max_rate_mib_s` in the JSON to share one payload budget across the process. Use `--max-rate 100` on hash, upload, sync, get or verify to override it in MiB/s. Zero or an omitted setting means unlimited. See [rate accounting](docs/design.md#payload-rate-limit).

The reader reconnects in the background if storage is down at startup or a session is lost. Reads wait up to `io_timeout_s` seconds (default 30) for a validated session. Keep namespace identifiers stable across paths and restarts.

Run `src/shim/test.sh` on Linux for the emulator suite and `src/shim/test.sh bench` for per-call measurements. After building with `src/shim/build.sh tests`, an unprivileged Linux user can run `src/shim/test-macos.sh --rate` with the Linux binaries to check the shared probes and all four rate windows.

For the bounded macOS suite, build with `src/shim/build.sh macos tests`. Copy the entire `zig-out/macos/` directory, preserving execute permissions. From the copy run `./test-macos.sh --probe` first, then `./test-macos.sh` as a regular user. The bundle needs no compiler or Python.

## Limits

- No TLS, no in-band authentication, no digests: run it on a network you trust and firewall the targets.
- Read-only enforcement is by convention: any host that reaches a target can write.

## License

MIT, see [LICENSE](LICENSE).
