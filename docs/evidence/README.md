# Evidence

## Linux: LD_PRELOAD sees Zig 0.17.1 std.Io file reads (2026-12-16)

`hook.c` logs and forwards `open*`, `openat*`, `pread*`, `preadv*`. `t.zig` reads a file through `std.Io.Dir.readFile`, `File.readPositional` and `std.c.pread`. Built on aarch64 Linux with `zig cc -shared` and `zig build-exe -lc` / `-lc++` (mlx-serve links libc++).

Output, identical for `-lc` and `-lc++`:

```
[hook] openat64
-- std.Io readFile
[hook] openat64
[hook] preadv64
-- got 64 bytes; std.Io openFile + readPositional
[hook] openat64
[hook] preadv64
-- readPositional 8; std.c.pread
[hook] pread
```

Why: `std.posix.system` is `std.c` when libc is linked, and `std/Io/Threaded.zig` calls `posix.system.openat64` / `preadv64` / `pread64`.

On macOS, `DYLD_INSERT_LIBRARIES` with `__interpose` was checked with an ad hoc signed mlx-serve build without hardened runtime. It loaded a model through the library with the same output as from local files.
