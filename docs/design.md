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

On both platforms `mlx-pack sync` publishes a real directory tree at `<tree_root>/<target>/<pack>/...`. Local placements are hard links to verified cache files or copies across volumes. Every remote file has a sized sparse stand-in. Sync stages the whole tree and its checksummed device and inode index together. Linux uses `renameat2(RENAME_EXCHANGE)` and macOS uses `renameatx_np(RENAME_SWAP)`. A shared lock on the index protects a retired generation until a later sync can remove it. Use a dedicated tree and a private cache outside it. Run the application unprivileged and keep the tree unchanged for its lifetime.

### Linux

Files placed remotely are sparse regular files with the correct length and mode `01000` (sticky bit only). Re-run sync to replace older, unmarked placeholders before deploying the reader. A checksummed index identifies each by device and inode. The kernel handles path resolution, directory enumeration and metadata, including Zig 0.17.1's raw getdents64 and statx calls.

The preloaded library checks the mode with `fstat` on an `O_PATH` descriptor. For a marked file it keeps that descriptor and serves intercepted reads from the pinned pack. A raw read on this descriptor fails with `EBADF`. If the reader cannot initialize or find the inode in the index, the shim returns `EIO` on a marked data open. Internal threads and forked children also get `EIO` on those opens. Other files, including unmarked mode-0000 files, open normally. Keep the tree read-only. With DAC override, a data open that bypasses interposition can still read sparse zeros. See the [glibc evidence](evidence/README.md). The Linux reader retains its 34 glibc hooks.

### Arm64 macOS

Sync creates each stand-in with **mode 0000**, sets its length on the creation fd, then sets **UF_NODUMP** with fchflags. An ordinary owner can set this flag. The permission bits deny data access. The flag distinguishes a marker from unrelated unreadable files. Sync and reader startup check fstatat without following a final symlink and require faccessat for read access to fail with EACCES. Use a private filesystem enforcing permissions, with no inherited ACL grants. Do not run with a privilege bypass. Without insertion a normal user can list and stat files, but a data open or fopen fails with EACCES.

Set `DYLD_INSERT_LIBRARIES` to the absolute path of `libmlx-pack.dylib` on the consumer itself. Use a dynamically linked, ad hoc signed executable without hardened runtime. SIP-protected launchers strip `DYLD_*`. The dylib registers `__DATA,__interpose` pairs. Its own calls reach libSystem directly.

| Entry points | Behavior |
|---|---|
| open, openat | Inspect fstatat metadata. A marked file requires a matching index entry and pin. Missing or invalid startup state and unindexed markers return EIO. Data writes are refused at open. |
| fstat | Only served descriptors report the saved regular-file metadata. Native stat and fstatat already see the correct size and identity. Directory enumeration stays native. |
| read, pread, readv, preadv, lseek | Share the Linux descriptor table and Zig reader. Positional calls leave the shared offset unchanged. |
| dup, dup2, fcntl, close, `close$NOCANCEL` | Share pins and position. F_DUPFD and F_DUPFD_CLOEXEC also duplicate. F_GETFL reports read-only and F_GETPATH returns the configured indexed path. F_NOCACHE, F_RDADVISE and F_RDAHEAD are hints with no local cache to manage. The kernel manages descriptor flags. |
| fopen | funopen callbacks handle fread, seeking and close. A served stream has no usable fileno. |
| mmap | Return ENODEV on served files. Keep every mapped file, including any containing shard, local. |

The served fd is the write end of an anonymous pipe with the peer closed. A bypass read fails with EBADF. The pipe identity detects descriptor reuse, and only the interposed fstat presents the saved stand-in stat. The table keeps a reference through in-flight operations. Both platforms register pthread_atfork handlers. Children close inherited transport references and get EIO on served reads or new marked opens. Private entry points, raw syscalls, fd passing, inherited descriptors after exec and unhooked loaders cannot fetch remote bytes. Use local placement for those consumers.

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

The **writer lease** is a delta lease on the host slots, as sanlock uses on shared disks. The CLI waits just over five seconds after announcing intent. An unexpired holder wins. While held, a dedicated thread renews the five-second lease every 2.5 seconds, independently of source and device progress. A late renewal cannot restore an expired lease. Each data or metadata write requires more than two seconds left on the last confirmed lease.

**Writer timing requirements.** All writers must use the same lease duration, a shared time base and coherent paths to the same namespace. The CLI limits transmission to one second per write including connection setup, queue waits and device splits. The five-second command timeout for responses grants no additional send time. Require the network and target to apply or discard all outstanding bytes within 500 ms of the last send, even after disconnect. Keep relative clock error below 100 ms and combined scheduling delays between checking time and starting the budget or sending below 300 ms. These limits total 1.9 seconds. If these conditions cannot hold, use external fencing before allowing takeover.

**Wear:** a heartbeat every 30 s is one 4 KiB write per host. That comes to about 24 GiB a year for six hosts.

## Placement and config

The CLI and preload library both read the file named by `MLX_PACK_CONFIG`. Run sync before launching the preload reader. The reader keeps its tree for its lifetime. Restart it to adopt a resync. Reserve two distinct slots from 0 to 255 per library and host, one for the reader process and one shared by get, sync, SHA-256 verification and the CLI writers. If omitted, sync_slot defaults to slot XOR 128. Use one target per namespace with multiple paths for initial connection and recovery.

```json
{
  "tree_root": "/srv/mlx/tree",
  "host": { "name": "reader", "slot": 1, "sync_slot": 129, "max_rate_mib_s": 100 },
  "local_reserve_gib": 96,
  "io_timeout_s": 30,
  "targets": {
    "lib1": {
      "transport": "tcp",
      "subnqn": "nqn.2014-08.org.example:packs",
      "nsid": 1,
      "paths": [{ "traddr": "192.0.2.10", "trsvcid": 4420 }]
    }
  },
  "packs": {
    "model": {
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

All sealed packs appear. Unconfigured packs default to remote. For configured packs the first matching rule wins and unmatched files default to local.
- `local`: copied to the cache during sync, CRC-checked, then read locally.
- `remote`: read over NVMe/TCP every time.
- `prefer-local`: local while free space stays above the reserve, otherwise remote.

## Build registries

Use one library per registry. Give each build a unique pack name, assign distinct writer slots and require every publisher to use `upload --create-only`. Keep a private SHA-256 manifest for each attempt. Share the trusted manifest only for a successful publication. This example publishes and checks a stable build directory on a formatted library.

```sh
mlx-pack hash ./build > build-42.sha256 &&
mlx-pack upload lib1 build-42 ./build --create-only --sha256-list build-42.sha256 &&
mlx-pack verify build-42 --target lib1 --sha256 --against build-42.sha256
```

For a local copy, start with a fresh destination and run the check inside it.

```sh
mlx-pack get build-42 ./out --target lib1 &&
(cd out && sha256sum -c ../build-42.sha256)
```

The CLI checks the directory and any manifest's path set before election. Once elected, the writer reloads the table it will commit. If the name has a sealed version, create-only stops before reservation or payload transfer. The CLI names the pack on stderr, prints `mlx-pack: PackExists` and exits 1. Under the [lease assumptions](#the-one-rule), a concurrent writer can lose with `LeaseBusy` or see the winner on reload. After contention or an uncertain commit, check the key against the trusted manifest before accepting it.

Create-only applies to one upload. Plain uploads still supersede a sealed version. After `rm`, the name is available immediately, even while a reader pins the tombstone. The new generation gets separate allocations. The old pin identifies both id and generation, so GC keeps its blocks until readers release them or their pins expire. Restrict replacement and removal if the registry must preserve every key.

### Registry table sizing

Choose `format --table-mib N` when initializing the namespace. The default is 16. The CLI accepts 1 through 4095 whole MiB per table, subject to device capacity. Two page-aligned copies, fixed metadata and alignment padding must leave at least one 16 KiB file allocation. **Formatting is destructive.** Move existing packs to a new library to change the size.

One measured pack of 2,000 files with a 64-byte key and paths averaging 59.8 bytes added 163,703 bytes to the table. These limits assume no free extents and enough data space.

| MiB per table | Total MiB for both copies | Sample versions |
|---:|---:|---:|
| 16 | 32 | 102 |
| 64 | 128 | 409 |
| 256 | 512 | 1,639 |

For about 300 such keys, use **64 MiB**. Allow 256 MiB if you expect more than 400 versions or substantial growth in path lengths or file counts. The table starts at 16 bytes. Add 39 bytes plus the name per version, 22 bytes plus the relative path per file and 16 bytes per free extent. Count names and paths in bytes. Tombstoned and superseded versions still count until collected.

Compare `table_used_bytes` with `table_bytes` in `status --json` for the active copy. The text view shows the same counts. Track free data space separately. If the new table would exceed capacity, upload fails with `TableRegionFull` before writing any payload. A commit rewrites the used prefix rounded to 4 KiB in chunks of at most 16 MiB, then writes one 4 KiB superblock. The 300-key example wrote 49,115,136 bytes per commit and took a median 60.4 ms on loopback, excluding election, table reload and file transfer.

## Offloading a folder

Use a stable source folder and a trusted manifest outside it. Run the CLI without preload. Stop on any error, including a failed redirect or a nonzero verification exit.

```sh
mlx-pack hash /models/model --max-rate 500 > model.sha256 &&
mlx-pack upload lib1 model /models/model --max-rate 500 --sha256-list model.sha256 &&
mlx-pack verify model --target lib1 --sha256 --against model.sha256 --max-rate 500 --json
```

- **Source proof.** Hash and upload walk the same regular files recursively. Symlinks and special files inside the folder are rejected. Empty directories, ownership and permissions are outside the pack. Hash emits lowercase SHA-256, two spaces and the relative path in bytewise path order. Newlines, carriage returns and backslashes use the sha256sum escape convention. Hash can run without a config. Its JSON form has `files` with `path`, `size_bytes` and `sha256`, plus `total_files` and `total_bytes`. Use the text form as a manifest. Both list options accept a binary `*` marker and blank lines. Duplicate paths, unsafe paths and malformed records cause an error.
- **Source cache.** On Linux the reader sets `O_DIRECT` on each source descriptor and uses 4 KiB aligned buffers, offsets and requests. It accepts a final short read ending at the observed length. Direct reads avoid filling the cache or asking the kernel to evict already hot pages. On macOS it sets `F_NOCACHE` before reading. Failure to enable the requested policy stops the operation. Filesystem support determines whether the kernel can bypass caching. Keep the source stable throughout the workflow. The walk and length checks cannot freeze concurrent changes.
- **Publication.** With `--sha256-list`, upload requires the same paths and computes SHA-256 over the source buffers already used for CRC32C. A mismatch aborts before sealing. Upload always flushes, rereads and checks the CRC32C of every file before publishing the new version. Only CRC32C is stored in the pack. Keep the SHA-256 list separately.
- **Independent verification.** `verify --sha256` locks the sync slot and pins the resolved generation as get does. It reads the entire version from the namespace, computing SHA-256 and CRC32C together. Without a list it reports digests and checks stored CRCs. With `--against`, it also requires a matching SHA-256 for each path. The command reports every discrepancy and exits nonzero for any failed, missing or extra file. A lost pin or I/O error also fails verification.
- **Deletion.** Only remove the local copy after all steps succeed and the verified generation matches the sealed upload. Ensure the source has stayed unchanged and the pack will be retained. The pin protects the read through a concurrent replacement or removal, then releases at command completion. A successful comparison proves the bytes of that generation at verification time. It provides no protection against later deletion or loss of the namespace.

The SHA verification JSON has `target`, `name`, `generation`, `files`, the file counts `ok`, `failed`, `missing`, `extra` and the sum `bytes_ok`. Each row includes `path`, `size_bytes`, `sha256` and `status`. A missing path has zero observed bytes and a null digest. An extra path exists only in the pack. The text summary includes total pack bytes.

## Payload rate limit

`host.max_rate_mib_s` sets a nonnegative whole number of MiB per second. It defaults to zero for unlimited transfers. Each process has its own token bucket shared by all files, targets and worker threads. Restart the reader to change it. For one command, `hash`, `upload`, `sync`, `get` and `verify` accept `--max-rate <MiB/s>` including zero. Budget separately for simultaneous processes on one host.

The bucket starts full and accrues at the configured rate on the awake clock. Its capacity is the smaller of 125 ms of credit and 1 MiB. It charges source reads and aligned namespace payload bytes, including write retries, readback, bounce buffers and replays. A large upload therefore uses about three bytes of budget per source byte. Local cache hits, destination writes, metadata, transport overhead and heartbeats are outside the budget. The limit controls admission, so completed calls can return many bytes at once.

Each payload write waits for tokens **before** checking the remaining lease, including on retry. Renewal uses a separate thread and never waits for credit. The [writer timing requirements](#the-one-rule) still apply to every admitted write.

## Local copies

Use `mlx-pack get <pack> <dir> [--target T] [--file PATH]... [--force] [--max-rate MiB/s] [--json]` to make a local copy for applications that read ordinary files. The destination contains pack-relative paths directly. It needs no index, cache or placement rules. The config requires a host identity, targets and a `packs` object, which can be empty. The tree root is optional for get.

- Omit `--file` for the whole pack. Each selection is an exact relative file path. Duplicate selections are copied once. Unknown names fail before any local changes.
- Opening the library checks every stored path with the upload validator. Get also applies local length limits to the entire pack, including unselected files. Paths must be relative, at most 4095 bytes, with components of 1 to 255 bytes. NUL, `.` and `..` components are forbidden. The operator's destination may be a symlink. Each directory below it is opened one component at a time without following symlinks. The final path must be absent or a regular file, even with `--force`.
- Get uses the sync slot to pin the selected generation before inspecting local files. The heartbeat protects the old blocks through concurrent replacement, removal and garbage collection. All reads use that snapshot. Keep slots distinct across hosts. A lost pin or failed transfer causes an error.
- Existing files with the same length and CRC32C are skipped. A difference requires `--force`. Before creating directories or files, get checks available space for all copies rounded up to filesystem blocks, plus 1 MiB per filesystem receiving data. Replacements need room for the entire temporary copy. Free space can change after the check.
- Each copy streams to a temporary file in the final directory. Get compares CRC32C to the pack record, syncs the file, renames it into place and syncs the directory. Publication is atomic per file. A failure may leave earlier files complete. A hard kill may also leave a temporary sibling. Rerun to check final names and copy the remaining files. Get leaves unrelated files alone. Avoid concurrent local changes to the destination.
- Text mode prints one `copied` or `skipped` line per finished file on stderr and a summary on stdout. JSON mode emits one document with `target`, `name`, `generation`, `files`, `bytes_copied` and `mib_per_s`. Each file has `path`, `size_bytes`, `crc32c` and `action`. The rate counts copied bytes only and includes checks of existing files.

## Reader recovery

The reader checks the local index and placeholder identities before connecting. If storage is down, indexed files can still open. On the first successful connection the library UUID, sealed pack versions and file paths must match the index. File lengths must match the placeholders. It establishes the namespace identity and confirms the pins for all still-open versions before allowing reads.

To move an export, start serving the same namespace at its new address. Write a complete config next to the original and rename it over the original. Mount the containing directory so the rename is visible to the reader. A bind mount of a single file keeps pointing at the old inode. The preload worker checks the config about once a second and on each recovery attempt. It applies `paths`, `subnqn` and `nsid` by target name. Missing or invalid files and removed targets leave the last usable settings in place. Changes to `host`, `tree_root`, `io_timeout_s` and the target set require a restart. Sync uses one snapshot.

Path order sets the preference for the next connection. Listing both addresses keeps the current connection in use, even if its preference changes. Once the current address, port, subsystem NQN and namespace number no longer match a listed path, the reader connects and verifies all pinned versions while reads continue. A failed attempt leaves the old session serving reads and the worker retries with backoff. Wait for `move done` before withdrawing the old export. Existing reads keep their queues until completion.

After an established connection fails, the preload reader tries the other configured paths in order, then retries the failed path. The background worker backs off between unsuccessful passes. A remote read waits up to `io_timeout_s` seconds for recovery (a positive integer, default 30). A timeout returns `EIO`. The worker keeps trying, so later calls can succeed. A read interrupted by the loss can be retried once.

Use the same namespace identifiers on every path. Preserve the target's namespace UUID across restarts, including when recreating Linux nvmet namespaces. The reader checks the namespace identifiers and library UUID before writing its slot. For targets with no identifiers, the library UUID is the only persistent identity check. It then re-registers the pins and compares each pack's files against the original table. Other hosts may publish newer generations. A continuously pinned version can survive replacement. After lease expiry, only versions still sealed and unchanged can be pinned again. A lost version returns `EIO` for the lifetime of the reader. Other versions resume.

## NVMe/TCP host

The host speaks NVMe/TCP only. Digests, TLS and authentication are not implemented.

- **Setup:** ICReq, Fabrics Connect, Property Get/Set, Identify, Set Features, Keep Alive.
- **Reads:** transport SGL with C2HData straight into the caller's buffer.
- **Writes:** in-capsule when they fit, otherwise R2T/H2CData.
- **Queues and paths:** several queues, each with its own TCP connection, shared by many threads. Discovery is the Get Log Page 0x70 call. On connection loss or ANA inaccessible, the host reconnects through the current path list.

## Tools

Build with `src/shim/build.sh` and Zig 0.17.1. The script takes Zig from `ZIG` or PATH. Add `macos`, `linux-arm64` or `linux-amd64` to cross-compile the CLI and preload library to `zig-out/`. To prepare the native tests, build and copy the standalone bundle.

Set `MLX_PACK_CONFIG` to a config like the one above. For initial discovery, start with empty `targets` and `packs` objects and the host and tree settings. Run the CLI without preload.

```sh
mlx-pack discover 192.0.2.10 --probe --emit-config
# Copy the returned targets into the config and check the subsystem and NSID.
mlx-pack format lib1 --confirm nqn.2014-08.org.example:packs
mlx-pack upload lib1 MyModel-4bit /models/MyModel-4bit
mlx-pack list
mlx-pack ls MyModel-4bit
mlx-pack status lib1
mlx-pack get MyModel-4bit ./local --target lib1
mlx-pack sync --max-rate 100
```

| Command | Purpose |
|---|---|
| `discover <addr> [port] [--probe] [--emit-config]` | List discovery records. The default port is 4420. `--probe` enumerates active namespaces on TCP NVM subsystems and reads 4 KiB at LBA 0. `--emit-config` emits JSON with a `targets` object, grouping paths by subsystem and NSID. Without probing it assumes NSID 1. With probing it includes only libraries and namespaces whose first page is zero. |
| `format <target> --confirm <subnqn> [--table-mib N] [--replace-library <uuid>]` | Initialize a namespace and print the new library UUID. Each [table](#registry-table-sizing) defaults to 16 MiB. Exact subsystem confirmation is mandatory. Replacement also requires the current library UUID and no live slots. |
| `hash <dir> [--max-rate MiB/s]` | Write a sorted sha256sum list or JSON with sizes and totals. |
| `upload <target> <name> <dir> [--create-only] [--sha256-list FILE] [--max-rate MiB/s]` | Recursively upload regular files and verify readback before publishing. A repeated name supersedes the previous generation unless [create-only](#build-registries) is set. Progress and the final payload rate go to stderr. |
| `get <pack> <dir> [--target T] [--file PATH]... [--force] [--max-rate MiB/s]` | [Copy one pinned generation](#local-copies) or selected files to a directory. |
| `list [--target T]` | Show every version, including tombstones and superseded packs awaiting collection. Show live pin holders, bytes by requested placement mode and local file counts by cache state. |
| `ls <pack> [--target T]` | Show paths, sizes, CRC32C, requested and resolved placement, and cache state. Unconfigured files are remote. The cache check uses the size and generation/checksum sidecar. Sync checks actual cached bytes. |
| `status <target>` | Show the library UUID and generation, namespace identifiers, capacity, used and free bytes, table capacity and usage, current writer and live slots. Used space includes metadata, allocation padding and pending reservations. |
| `verify <pack> [--target T] [--max-rate MiB/s]` | Read every byte, check CRC32C and report MiB/s. Plain verify is read-only and rechecks the sealed generation at the end. |
| `verify <pack> --sha256 [--against FILE] [--target T] [--max-rate MiB/s]` | [Pin and check a generation](#offloading-a-folder), optionally against a source manifest. |
| `rm <pack> [--target T]` | Tombstone the current version under the writer lease. |
| `gc <target> [--dry-run]` | Report obsolete versions, allocated bytes, the first host protecting each retained version and abandoned reservations. A dry run previews collection without a lease. |
| `sync [--max-rate MiB/s]` | Materialize the local cache, remote placeholders and index, then atomically publish the tree. |

Use `--json` on discover, hash, get, list, ls, status, verify or gc with `--dry-run` for one document on stdout. Other views use aligned tables. Errors go to stderr and return a nonzero exit status. Pack lookups search sealed versions across the configured targets. Use `--target` to choose between matches or limit the search. UUIDs and checksums are lowercase hexadecimal.

**Format is destructive.** Verify exclusive access across all hosts before formatting. An empty probe says only that the first page was zero. Format reads the first and last MiB and checks for mlx-pack, MBR, GPT, LVM2, ext2/3/4, XFS, btrfs, ZFS, Linux swap and LUKS signatures. Unknown data can be overwritten. A damaged library with no readable snapshot cannot be replaced with this command. After stopping all users, allow three heartbeat intervals for live slots to expire.

The preload reader reserves `host.slot`. Get, sync, SHA-256 verification and writers reserve `host.sync_slot`. Linux uses a nonblocking abstract socket lock per host name and slot, so run processes sharing an identity in the same network namespace. macOS uses a machine-wide nonblocking file lock in `/private/var/tmp` keyed by the same name digest and slot. Leave the lock files in place. Closing the descriptor or exiting releases the lock. Assign distinct on-disk slots on each library even across different host names and network namespaces. Sync also locks publication of its tree. Upload, rm and collection follow the on-disk writer election and renewal protocol. An interrupted upload can leave reserved space until collection or the next successful mutation. After a lost connection during publication, check `list` before retrying.

Local cache pruning (`cache --prune`) and a read-only sharing target (`serve`) remain planned.
