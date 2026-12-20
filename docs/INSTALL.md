# Using mlx-pack

`bin/mlx-pack` is the command line tool. `lib/` holds the preload library that lets mlx-serve read packs from the storage namespace as if they were local files. Linux builds need glibc 2.35 or later. The macOS build needs Apple Silicon and macOS 15 or later.

The host needs no root access, driver or mount. It must reach the NVMe/TCP target directly. There is no TLS or authentication, so use a trusted network.

## 1. Write a config

Save this as `mlx-pack.json` and replace the address, subsystem name and paths. Every host needs its own `name`, `slot` and `sync_slot`.

```json
{
  "tree_root": "/srv/mlx/tree",
  "host": { "name": "host-a", "slot": 1, "sync_slot": 129 },
  "targets": {
    "lib1": {
      "subnqn": "nqn.2014-08.org.example:packs",
      "nsid": 1,
      "paths": [{ "traddr": "192.0.2.10", "trsvcid": 4420 }]
    }
  },
  "packs": {}
}
```

```sh
export MLX_PACK_CONFIG=$PWD/mlx-pack.json
```

## 2. Publish a model

`format` erases the namespace. Run it once, on an empty namespace that nothing else uses.

```sh
bin/mlx-pack format lib1 --confirm nqn.2014-08.org.example:packs
bin/mlx-pack upload lib1 my-model /path/to/my-model
bin/mlx-pack list
```

## 3. Use it

Copy it to local disk:

```sh
bin/mlx-pack get my-model ./my-model
```

Or let mlx-serve read it over the network. `sync` builds a directory tree that looks like the model folders:

```sh
bin/mlx-pack sync

# Linux
LD_PRELOAD=$PWD/lib/libmlx-pack.so mlx-serve --model /srv/mlx/tree/lib1/my-model

# macOS
DYLD_INSERT_LIBRARIES=$PWD/lib/libmlx-pack.dylib mlx-serve --model /srv/mlx/tree/lib1/my-model
```

On macOS, set `DYLD_INSERT_LIBRARIES` directly in front of the program. System tools such as `nohup` and `nice` drop it. The program must not use the hardened runtime. If a browser downloaded the archive, first run `xattr -dr com.apple.quarantine` on the extracted folder.

The weights are read from storage on every start. Files that are memory-mapped must be placed locally, which the `packs` section of the config controls. See the [design document](https://github.com/thoro/mlx-pack/blob/main/docs/design.md) for placement rules, limits and the on-disk format.
