# Design

## Goal

mlx-serve reads model packs (safetensors shards, configs, tokenizers, lookup tables) from a local folder. mlx-pack lets it read them from NVMe namespaces shared over NVMe/TCP instead.
- Many hosts share one copy.
- Each file can be read remotely or cached locally.
- mlx-serve needs no change.

macOS has no NVMe-oF initiator and no supported way to add a network block device, so everything runs in user space.

## Read paths

| Reader in mlx-serve | Reads | When |
|---|---|---|
| Safetensors load (`sdk/weights`) | weight shards | at load |
| Pack folder (`PackDir`) | config, index, headers | at load |
| Streamed experts | expert banks | per request |
| Engram tables (DeepSeek V4.1) | 4 KB rows | per request |
| qwen4 n-gram table | table regions, memory-mapped | per request |
| ~80 other files | small files | at load |

## How mlx-serve reaches the data: interposition

A preloaded library (`LD_PRELOAD` on Linux, `DYLD_INSERT_LIBRARIES` with `__interpose` on macOS) answers file calls for a virtual prefix such as `/nvme/<library>/<pack>/...`. Packs then look like ordinary folders to `--model-dir`, `/v1/models` and rescan.

- **Calls covered:** `open`/`openat`, `pread`/`preadv`/`read`, `lseek`, the `stat` family, `statfs`, `fcntl` (F_NOCACHE, F_RDAHEAD, F_RDADVISE as no-ops), `realpath`, `opendir`/`readdir`, `close`.
- **Linux works:** with libc linked, Zig 0.17.1's `std.Io` file calls go through glibc (`openat64`, `preadv64`, `pread`), so `LD_PRELOAD` sees them; see [evidence](evidence/README.md).
- **macOS needs checking:** the mlx-serve build must not use the hardened runtime.
- **Memory-mapped files** (qwen4 n-gram table, GGUF, ANE packs) can only be placed `local`.

## Library format on a namespace

- **Superblocks A and B** at offsets 0 and 4096. Each holds magic, version, library UUID, generation, `lba_bytes`, region offsets and CRC32C. Readers take the newest valid one, so a torn write leaves the other intact.
- **Pack table**, written A/B with the superblock:
  - packs: name, id, generation, sealed / tombstoned, writer host
  - files per pack: path, offset, length, CRC32C
  - free extents
- **Host slots:** 256 × 4 KiB. Each host writes only its own slot: heartbeat, packs in use, write intent.
- **Data:** files are copied byte for byte and 16 KiB-aligned, so existing parsers read them unchanged.

### The one rule

**A sealed pack's blocks never change while any host may read them.** Remote reads happen during requests, so overwriting a pack in use would return wrong data silently.

| Operation | What it does |
|---|---|
| Upload | take the writer lease, write into free space, read back and verify, publish a new table generation |
| Replace | a new version at new blocks; the old one stays until collected |
| `rm` | marks a tombstone |
| `gc` | frees space only when no live host slot lists the pack |

The **writer lease** is a delta lease on the host slots, as sanlock uses on shared disks. It needs no NVMe reservations.

**Wear:** a heartbeat every 30 s is one 4 KiB write per host. That comes to about 24 GiB a year for six hosts.

## Placement and config

A config file lists targets and packs. A separate tool may rewrite the targets (paths after a storage migration); mlx-pack re-reads the file when it changes.

```json
{
  "local_reserve_gib": 96,
  "targets": {
    "lib1": {
      "transport": "tcp",
      "subnqn": "nqn.2014-08.org.example:packs",
      "nsid": 1,
      "paths": [{ "traddr": "192.0.2.10", "trsvcid": 4420 }]
    }
  },
  "packs": {
    "DeepSeek-V4.1-Flash-r0": {
      "target": "lib1",
      "cache_dir": "/path/on/local/ssd",
      "placement": [
        { "glob": "engram/**", "mode": "prefer-local" },
        { "glob": "*.safetensors", "mode": "remote" },
        { "glob": "**", "mode": "local" }
      ]
    }
  }
}
```

Placement modes, first matching rule wins:
- `local`: copied to the cache on first use, CRC-checked, then read locally.
- `remote`: read over NVMe/TCP every time.
- `prefer-local`: local while free space stays above the reserve, otherwise remote.

## NVMe/TCP host

The host speaks NVMe/TCP only. Digests, TLS and authentication are not implemented.

- **Setup:** ICReq, Fabrics Connect, Property Get/Set, Identify, Set Features, Keep Alive.
- **Reads:** transport SGL with C2HData straight into the caller's buffer.
- **Writes:** in-capsule when they fit, otherwise R2T/H2CData.
- **Queues and paths:** several queues, each with its own TCP connection, shared by many threads. Discovery is the Get Log Page 0x70 call. On connection loss or ANA inaccessible, the host reconnects through the current path list.

## Tools (planned)

| Command | Purpose |
|---|---|
| `mlx-pack discover <addr> [--probe] [--emit-config]` | NVMe discovery; `--probe` reads each namespace's 4 KiB superblock to tell packs from other volumes |
| `mlx-pack list`, `ls <pack>` | packs, sources, placement decisions, cache state, which hosts have a pack loaded |
| `mlx-pack upload / rm / gc / verify` | write to and maintain a library |
| `mlx-pack cache [--prune]` | local cache use against the reserve |
| `mlx-pack serve` | read-only target over a host's local packs, built as a library view in memory with no copy, so peers can share packs (e.g. two Macs over Thunderbolt, Linux hosts over 100G). Needs a rate limit, a bind address and a host allowlist. |
