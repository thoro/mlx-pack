# mlx-pack

Read model packs for [mlx-serve](https://github.com/ddalcu/mlx-serve) straight from shared NVMe namespaces over NVMe/TCP. It needs no kernel initiator, no file system and no driver, and runs on Apple Silicon macOS and on Linux (e.g. DGX Spark).

**Status: early work.** The NVMe/TCP host and the pack library exist and pass their tests. Those tests run against an in-repo emulator target and file-backed devices; interoperability with Linux `nvmet` is not yet tested. The interposition shim, the `mlx-pack` CLI and the peer server are planned.

## Parts

| Path | What | State |
|---|---|---|
| `src/blockdev.zig` | The block-device contract between the two parts below | done |
| `src/nvme/` | User-space NVMe/TCP host: connect, identify, read, write, flush, several queues, batch reads, discovery, ANA, reconnect through a path list. Includes an in-process test target. | done, emulator-tested |
| `src/lib/` | A library of packs on one namespace: A/B superblocks, pack table, host slots, writer lease, upload / rm / gc, config file, per-file placement (local, remote, prefer-local), local cache | done, file-device-tested |
| shim | `LD_PRELOAD` / `DYLD_INSERT_LIBRARIES` library that serves pack files under a virtual path to an unchanged mlx-serve | planned |
| CLI | `mlx-pack discover / list / ls / upload / rm / gc / cache / verify` | planned |
| `mlx-pack serve` | Read-only NVMe/TCP target that serves a host's local packs to its peers | planned |

Design: [docs/design.md](docs/design.md).

## Build and test

Zig 0.17.1 (the version mlx-serve pins):

```sh
zig test src/nvme/all.zig -lc
zig test src/lib/all.zig -lc
zig build-exe src/nvme/bench.zig -lc -O ReleaseFast   # loopback benchmark against the test target
```

## Limits

- No TLS, no in-band authentication, no digests: run it on a network you trust and firewall the targets.
- Read-only enforcement is by convention: any host that reaches a target can write.

## License

MIT, see [LICENSE](LICENSE).
