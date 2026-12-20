"""Black-box operator tests using the built CLI, preload reader and loopback target."""
import contextlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess as sp
import sys
import tempfile
import time

LINUX = sys.platform.startswith("linux")
BIN = Path("zig-out").resolve()
CLI = BIN / "mlx-pack"
ADDR = "127.0.0.1"
MIB = 1 << 20
# Hosts with little free space can shrink the large file, e.g. to 1024 MiB.
BIG_MIB = int(os.environ.get("MLX_PACK_TEST_BIG_MIB", "4096"))
BIG = BIG_MIB * MIB + 4097
LOCAL_MIB = int(os.environ.get("MLX_PACK_TEST_LOCAL_MIB", "256"))
PARTIAL_MIB = int(os.environ.get("MLX_PACK_TEST_PARTIAL_MIB", "512"))
LOCAL = LOCAL_MIB * MIB + 19
CAPACITY = (BIG_MIB + LOCAL_MIB + PARTIAL_MIB + 256) * MIB
NQN = "nqn.2026-01.test:memory"
FORMAT = ["format", "lib1", "--confirm", NQN]


def run(*args, fail=None, env=None, timeout=600):
    p = sp.run([CLI, *args], env=env, capture_output=True, text=True, timeout=timeout)
    if fail:
        assert p.returncode > 0 and fail in p.stderr and not p.stdout, (args, p)
        return p.stderr
    assert p.returncode == 0, (args, p)
    return p.stdout


def fields(obj, names):
    assert set(obj) == set(names.split()), obj


def document(*args):
    """Golden field names, including the nested records commands actually returned."""
    doc = json.loads(run(*args, "--json"))
    if "--emit-config" in args:
        fields(doc, "targets")
        for t in doc["targets"].values():
            fields(t, "transport subnqn nsid paths")
            for path in t["paths"]:
                fields(path, "traddr trsvcid")
    elif args[0] == "discover":
        fields(doc, "entries")
        for e in doc["entries"]:
            fields(e, "subnqn traddr trsvcid portid trtype subtype nsid kind uuid signature")
    elif args[0] == "list":
        fields(doc, "packs")
        for p in doc["packs"]:
            fields(p, "target name generation state files size_bytes pins local_bytes "
                      "remote_bytes prefer_local_bytes cached missing stale")
    elif args[0] == "ls":
        fields(doc, "target name generation files")
        for f in doc["files"]:
            fields(f, "path size_bytes crc32c requested placement cache")
    elif args[0] == "get":
        fields(doc, "target name generation files bytes_copied mib_per_s")
        for f in doc["files"]:
            fields(f, "path size_bytes crc32c action")
            assert f["action"] in ("copied", "skipped")
    elif args[0] == "status":
        fields(doc, "target uuid generation capacity_bytes used_bytes free_bytes "
                    "table_bytes table_used_bytes writer hosts namespace")
        fields(doc["namespace"], "subnqn nsid lba_bytes uuid nguid eui64")
        for h in doc["hosts"]:
            fields(h, "name slot heartbeat_age_ms pins")
        if doc["writer"]:
            fields(doc["writer"], "name slot remaining_ms")
    elif args[0] == "verify":
        fields(doc, "target name generation size_bytes mib_per_s")
    elif args[0] == "gc":
        fields(doc, "dry_run versions file_bytes orphan_bytes")
        for v in doc["versions"]:
            fields(v, "name generation allocated_bytes pinned_by")
    else:
        raise AssertionError(args)
    return doc


def wait_for(check, seconds=20):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if result := check():
            return result
        time.sleep(0.02)
    raise AssertionError("timed out waiting for emulator state")


@contextlib.contextmanager
def process(*argv, **kwargs):
    with sp.Popen(argv, stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.PIPE, text=True, **kwargs) as p:
        try:
            yield p
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()


@contextlib.contextmanager
def target(path, size, nsid, shift):
    with open(path, "wb") as file:
        file.truncate(size)
    # Scale the slow mode so a shrunken large file is copied for as long.
    slow_ms = str(20 * 4096 // BIG_MIB)
    with process(BIN / "cli-target", path, str(nsid), str(shift), slow_ms) as p:
        port = p.stdout.readline().strip()
        assert port, p.stderr.read()

        def counters(cmd="t"):
            p.stdin.write(cmd)
            p.stdin.flush()
            return tuple(map(int, p.stdout.readline().split()))

        try:
            yield ["discover", ADDR, port], counters
        finally:
            _, err = p.communicate("q", timeout=10)
            assert p.returncode == 0, err


def configure(config, filename="config"):
    Path(filename).write_text(json.dumps(config))
    return dict(os.environ, MLX_PACK_CONFIG=str(Path(filename).absolute()))


def signatures(discover, counters):
    run("format", "lib1", "--confirm", NQN + "x", fail="SubnqnConfirmationMismatch")
    run("format", "lib1", fail="--confirm")
    run(*FORMAT, "--replace-library", "0" * 32, fail="NoLibraryToReplace")
    label = 256 * 1024
    uber = (0x00BAB10C).to_bytes(8, "little")
    zec = (0x210DA7AB10C7A11).to_bytes(8, "big")
    with open("ns", "r+b", buffering=0) as file:
        for name, offset, magic in [
            ("mlx-pack", 0, b"MLXPACK1"), ("mlx-pack", 4096, b"MLXPACK1"),
            ("MBR", 510, b"\x55\xaa"), ("GPT", 4096, b"EFI PART"),
            ("GPT", CAPACITY - 4096, b"EFI PART"), ("GPT", CAPACITY - 512, b"EFI PART"),
            ("LVM2 PV", 512, b"LABELONE"), ("ext2/3/4", 1080, b"\x53\xef"),
            ("XFS", 0, b"XFSB"), ("btrfs", 0x10040, b"_BHRfS_M"),
            ("ZFS", label // 2, uber), ("ZFS", CAPACITY - label // 2, uber),
            ("ZFS", CAPACITY - 3 * label // 2 - 40, zec),
            ("Linux swap", 4096 - 10, b"SWAPSPACE2"),
            ("Linux swap", 65536 - 10, b"SWAP-SPACE"),
            ("LUKS", 0, b"LUKS\xba\xbe"), ("LUKS", 16384, b"SKUL\xba\xbe"),
        ]:
            os.pwrite(file.fileno(), magic, offset)
            reads = counters()[0]
            run(*FORMAT, fail=name)
            assert counters()[0] >= reads + 2
            if offset < 4096:
                e, = document(*discover, "--probe")["entries"]
                assert e["kind"] == "other" and name in e["signature"], e
                assert not document(*discover, "--probe", "--emit-config")["targets"]
            os.pwrite(file.fileno(), bytes(len(magic)), offset)
    assert counters()[1:] == (0, 0)
    old = run(*FORMAT, "--table-mib", "64").strip()
    assert document("status", "lib1")["table_bytes"] == 64 * MIB
    before = counters()[1:]
    run(*FORMAT, fail="--replace-library")
    run(*FORMAT, "--replace-library", "0" * 32, fail="LibraryConfirmationMismatch")
    assert counters()[1:] == before
    uuid = run(*FORMAT, "--replace-library", old).strip()
    assert uuid != old and len(bytes.fromhex(uuid)) == 16
    assert f"mlx-pack library {uuid}" in run(*discover, "--probe")
    assert document(*discover, "--probe")["entries"][0]["uuid"] == uuid
    assert document(*discover, "--probe", "--emit-config")["targets"]["lib1"]["nsid"] == 7
    print("Format and signature refusals passed")
    return uuid


def sparse(path, size):
    with open(path, "wb") as f:
        for pos in (0, size // 2, size - 8192):
            f.seek(pos)
            f.write(os.urandom(8192))


def source():
    Path("cache").mkdir()
    Path("tiny").mkdir()
    Path("tiny/check").write_bytes(b"123456789")
    Path("source/nested/deep").mkdir(parents=True)
    Path("source/nested/deep/check").write_bytes(b"123456789")
    Path("source/optional").write_bytes(b"prefer")
    sparse("source/large", BIG)
    sparse("source/local", LOCAL)
    return BIG + LOCAL + 15


def registry(config):
    Path("build").mkdir()
    Path("build/check").write_bytes(b"second")
    with target("registry", 64 * MIB, 7, 12) as (discover, counters):
        config = dict(config, **document(*discover, "--emit-config", "--probe"))
        configure(config)
        for value in ("0", "-1", "1.5", "x", "4096", "4294967296"):
            run(*FORMAT, "--table-mib", value, fail="InvalidTableSize")
        run(*FORMAT, "--table-mib", "32", fail="InvalidGeometry")
        run(*FORMAT, "--table-mib", "1", "--table-mib", "2", fail="Usage")
        assert counters()[1:] == (0, 0)
        run(*FORMAT, "--table-mib", "1")
        empty = document("status", "lib1")
        assert empty["table_bytes"] == MIB and empty["table_used_bytes"] == 16
        upload = ("upload", "lib1", "build-key")
        run(*upload, "tiny", "--create-only")
        first = document("ls", "build-key")
        assert first["generation"] == 2 and first["files"][0]["crc32c"] == "e3069283"
        before = counters("b")[1]
        err = run(*upload, "build", "--create-only", fail="mlx-pack: PackExists")
        assert "build-key" in err and "Uploading" not in err, err
        # Only the writer slot changes for intent, acquisition and release.
        assert counters("b")[1] - before == 3 * 4096
        assert document("ls", "build-key") == first
        assert document("verify", "build-key")["generation"] == 2
        run(*upload, "build")
        assert document("verify", "build-key")["size_bytes"] == 6
        run("rm", "build-key")
        run(*upload, "tiny", "--create-only")
        assert document("ls", "build-key") == dict(first, generation=5)

        # Long paths fill the table without exhausting the data region.
        deep = Path("wide", "a" * 200, "b" * 200, "c" * 200)
        deep.mkdir(parents=True)
        for i in range(1500):
            (deep / f"{i:080d}").touch()
        status = document("status", "lib1")
        assert status["table_used_bytes"] == 16 + 3 * (39 + len("build-key") + 22 + len("check"))
        text = run("status", "lib1").splitlines()
        assert "TABLE BYTES" in text[0] and "TABLE USED BYTES" in text[0]
        assert text[1].split()[6:8] == [str(MIB), str(status["table_used_bytes"])]
        before = counters("b")[1]
        run(*upload, "wide", fail="mlx-pack: TableRegionFull")
        assert counters("b")[1] - before == 3 * 4096
        after = document("status", "lib1")
        for key in ("generation", "free_bytes", "table_used_bytes"):
            assert after[key] == status[key]
        assert document("verify", "build-key")["generation"] == 5
        print("Table size validation, exact usage and overflow without publication passed")

        rival = configure(dict(config, host=dict(name="b", slot=3, sync_slot=131)), "rival")
        race = ("upload", "--create-only", "lib1", "race-key")
        before = counters()[1]
        with process(CLI, *race, "tiny") as one:
            wait_for(lambda: counters()[1] > before)
            with process(CLI, *race, "build", env=rival) as two:
                results = {p: p.communicate(timeout=30) for p in (one, two)}
                assert sorted(p.returncode for p in results) == [0, 1], results
                out, err = results[one if one.returncode else two]
                assert not out and ("mlx-pack: LeaseBusy" in err or "mlx-pack: PackExists" in err), err
                winner_size = 9 if one.returncode == 0 else 6
        winner = document("verify", "race-key")
        assert winner["generation"] == 6 and winner["size_bytes"] == winner_size
        assert document("status", "lib1")["writer"] is None
        print("Create-only refused duplicates without data writes and elected one concurrent publisher")


def writer_failures(config):
    Path("stall").mkdir()
    sparse("stall/file", 9 * MIB + 123)
    with target("faults", 128 * MIB, 7, 12) as (discover, counters):
        entry = document(*discover, "--probe", "--emit-config")["targets"]["lib1"]
        config = dict(config, targets={"lib1": entry})
        configure(config)
        run(*FORMAT)
        args = ("upload", "lib1", "model", "stall")
        # Linux only. The stall helper intercepts pread through LD_PRELOAD.
        if LINUX:
            env = dict(os.environ, LD_PRELOAD=str(BIN / "stall.so"))
            # The helper would also stall a second pass over the source.
            Path("stall.sha256").write_text(run("hash", "stall"))
            with process(CLI, *args, "--sha256-list", "stall.sha256", env=env) as writer:
                assert writer.stdout.readline().strip() == "waiting", writer.stderr.read()
                start = time.monotonic()
                held = document("status", "lib1")["writer"]
                assert held["name"] == "a" and held["slot"] == 129, held
                rival = configure(dict(config, host=dict(name="b", slot=3, sync_slot=131)), "second")
                run("upload", "lib1", "contender", "tiny", env=rival, fail="LeaseBusy")
                time.sleep(0.5)
                assert time.monotonic() - start > 5
                assert document("status", "lib1")["writer"]["remaining_ms"] > 2000
                _, err = writer.communicate("x", timeout=15)
                assert writer.returncode == 0 and "ETA" in err and "bytes written" in err, err
            print("Writer renewed through a source read stalled beyond expiry and excluded a contender")
        else:
            run(*args)

        # A partial H2C write must either be repaired on a validated connection
        # under the same lease or leave the previous version intact.
        assert counters("d") == (0,)
        run(*args)
        assert counters("r") == (1,)
        run("verify", "model")
        old, good = document("list")["packs"]
        assert old["state"] == "superseded" and good["generation"] == 3
        Path("stall/file").write_bytes(os.urandom(9 * MIB + 123))
        counters("f")
        err = run(*args, fail="Upload stopped")
        assert "PathLost" in err and counters("r")[0] > 2, err
        assert document("status", "lib1")["writer"] is None
        assert document("list")["packs"] == [old, good]
        run("verify", "model")
        print("One dropped payload recovered and repeated drops preserved the prior generation")

        if not LINUX:
            return  # The expired writer case also uses the stall helper.
        # Suspending the entire process also stops renewal. It must not
        # resume sending data on the strength of the old lease. Use one
        # chunk so no other thread can be mid-send at the stop signal.
        Path("stall/file").write_bytes(b"x" * MIB)
        with process(CLI, *args, env=env) as writer:
            assert writer.stdout.readline().strip() == "waiting", writer.stderr.read()
            writer.send_signal(signal.SIGSTOP)
            os.waitpid(writer.pid, os.WUNTRACED)
            time.sleep(5.5)
            assert document("status", "lib1")["writer"] is None
            before = counters()[1]
            writer.send_signal(signal.SIGCONT)
            _, err = writer.communicate("x", timeout=15)
            assert writer.returncode == 1 and "LeaseLost" in err, err
            assert counters()[1] == before
        assert document("list")["packs"] == [old, good]
        run("verify", "model")
        print("An expired writer submitted no further writes")


def upload(total):
    start = time.monotonic()
    with process(CLI, "upload", "lib1", "model", "source") as writer:
        _, err = writer.communicate(timeout=600)
        assert writer.returncode == 0 and "MiB/s including readback" in err, err
    print(err.strip())
    print(f"Upload wall {time.monotonic() - start:.3f} s including election, {total} bytes")


def views(uuid, counters, total):
    before = counters()[1:]
    run(*FORMAT, "--replace-library", uuid, fail="LiveHost")
    row, = document("list")["packs"]
    assert row == dict(target="lib1", name="model", generation=2, state="sealed", files=4,
                       size_bytes=total, pins=[], local_bytes=LOCAL, remote_bytes=BIG + 9,
                       prefer_local_bytes=6, cached=0, missing=2, stale=0), row
    files = {f["path"]: f for f in document("ls", "model")["files"]}
    assert files["large"]["size_bytes"] == BIG and files["large"]["cache"] is None
    assert files["nested/deep/check"]["crc32c"] == "e3069283"
    assert files["optional"]["placement"] == "local"
    status = document("status", "lib1")
    assert status["uuid"] == uuid and status["generation"] == 2 and status["writer"] is None
    assert status["table_bytes"] == 16 * MIB and status["table_used_bytes"] > 16
    assert status["used_bytes"] + status["free_bytes"] == status["capacity_bytes"] == CAPACITY
    assert status["namespace"]["nsid"] == 7 and status["namespace"]["uuid"] == "01" * 16
    assert any(h["slot"] == 129 for h in status["hosts"])
    for args in (["list", "--target", "lib1"], ["ls", "model"], ["status", "lib1"]):
        print(run(*args).strip())
    start = time.monotonic()
    result = document("verify", "model")
    assert result["size_bytes"] == total and result["mib_per_s"] > 0
    print(f"Verify wall {time.monotonic() - start:.3f} s, {result['mib_per_s']:.2f} MiB/s")
    assert document("gc", "lib1", "--dry-run")["versions"] == []
    assert counters()[1:] == before


def hostile_paths(config):
    with target("bad", 64 * MIB, 7, 12) as (discover, counters):
        configure(dict(config, **document(*discover, "--emit-config", "--probe")))
        # The test writer first produces a valid pair of empty files, then
        # changes only the second path and recomputes both checksums.
        counters("0")
        assert len(document("get", "paths", "valid")["files"]) == 2
        assert Path("valid/safe").read_bytes() == b""
        before = counters()[1:]
        for case in "12345678":
            counters(case)
            error = "NameTooLong" if case == "8" else "InvalidTable"
            run("get", "paths", "refused", "--file", "safe", fail=error)
            assert not Path("refused").exists() and not Path("x").exists()
        assert counters()[1:] == before
    configure(config)
    print("Invalid shared paths refused before extracting even a safe subset")


def space_check():
    # Linux only. Mount inside a private user/mount namespace. Check the
    # empty mount and a missing destination on it before it disappears.
    Path("small").mkdir()
    sp.run(["unshare", "--user", "--map-root-user", "--mount", "bash", "-ec", """
        mount -t tmpfs -o size=2m tmpfs small
        for dest in small small/missing; do
            if "$1" get model "$dest" 2>error; then exit 1; fi
            grep -q 'Insufficient space' error
            test -z "$(ls -A small)"
        done
        "$1" get model small --file optional
        cmp source/optional small/optional
        # Leave less than the safety margin. An all-skipped rerun still fits.
        dd if=/dev/zero of=small/pad bs=1024 count=1100 2>/dev/null
        "$1" get model small --file optional 2>progress
        grep -q 'skipped optional' progress
    """, "space-check", CLI], check=True, timeout=30, capture_output=True)
    print("Small tmpfs refused before writes and skipped files excluded")


def compare_copy(directory):
    for src in Path("source").rglob("*"):
        if src.is_file():
            sp.run(["cmp", src, Path(directory) / src.relative_to("source")], check=True)


def copies(total, counters):
    check = "nested/deep/check"
    args = ("get", "model", "subset", "--target", "lib1", "--file", check)
    before = counters()[1:]
    run(*args, "--file", "nested", fail="Unknown pack file")
    assert not Path("subset").exists() and counters()[1:] == before
    doc = document(*args, "--file", "optional", "--file", check)
    assert doc["bytes_copied"] == 15 and len(doc["files"]) == 2
    assert {r["path"] for r in doc["files"]} == {"optional", check}
    assert all(r["action"] == "copied" for r in doc["files"])
    assert not Path("subset/large").exists() and not Path("subset/local").exists()
    local = Path("subset") / check
    assert local.read_bytes() == b"123456789"
    local.write_bytes(b"987654321")
    run(*args, fail="--force")
    assert local.read_bytes() == b"987654321"
    Path("alias").symlink_to("subset")
    p = sp.run([CLI, "get", "model", "alias", "--file", check, "--file", "optional", "--force"],
               capture_output=True, text=True, timeout=30, check=True)
    assert set(p.stderr.splitlines()) == {"copied " + check, "skipped optional"}, p
    assert "SKIPPED" in p.stdout and "MiB/s" in p.stdout and local.read_bytes() == b"123456789"

    Path("outside").mkdir()
    local.unlink()
    local.symlink_to(Path("outside").absolute() / "leaf")
    run(*args, "--force", fail="NotRegularFile")
    assert local.is_symlink()
    local.unlink()
    os.mkfifo(local)
    run(*args, "--force", fail="NotRegularFile", timeout=5)
    local.unlink()
    local.mkdir()
    run(*args, "--force", fail="NotRegularFile")
    shutil.rmtree("subset/nested/deep")
    Path("subset/nested/deep").symlink_to(Path("outside").absolute())
    run(*args, "--force", fail="Checking " + check)
    assert not list(Path("outside").iterdir())
    print("Subsets, missing paths, progress, checksum repair and symlink refusals passed")

    # Kill after payload writes have started and before the final rename.
    with process(CLI, "get", "model", "resume", "--file", "large", "--max-rate", "128") as p:
        wait_for(lambda: any(0 < f.stat().st_size < BIG for f in Path("resume").glob("*")))
        p.kill()
        assert p.wait(timeout=10) == -signal.SIGKILL
    assert not Path("resume/large").exists()
    start = time.monotonic()
    full = document("get", "model", "resume")
    elapsed = time.monotonic() - start
    assert (full["target"], full["name"], full["generation"]) == ("lib1", "model", 2)
    assert full["bytes_copied"] == total and full["mib_per_s"] > 0
    expected = [dict(path=f["path"], size_bytes=f["size_bytes"], crc32c=f["crc32c"], action="copied")
                for f in document("ls", "model")["files"]]
    assert full["files"] == expected
    compare_copy("resume")
    print(f"Get wall {elapsed:.3f} s, {total / MIB / elapsed:.2f} MiB/s, "
          f"CLI reported {full['mib_per_s']:.2f} MiB/s for {total} bytes")
    inode = Path("resume/large").stat().st_ino
    repeat = document("get", "model", "resume")
    assert repeat["bytes_copied"] == repeat["mib_per_s"] == 0
    assert repeat["files"] == [dict(f, action="skipped") for f in expected]
    assert Path("resume/large").stat().st_ino == inode
    shutil.rmtree("resume")
    print("SIGKILL, complete byte comparison and all-skipped rerun passed")


def sync(config, counters):
    alt = configure(dict(config, tree_root=str(Path("elsewhere").absolute())), "alternate")
    start = time.monotonic()
    before = counters()[1]
    with process(CLI, "sync", "--max-rate", "128" if LOCAL_MIB < 256 else "0") as p:
        wait_for(lambda: counters()[1] > before)
        run("upload", "lib1", "racing", "tiny", env=alt, fail="host.sync_slot", timeout=2)
        _, err = p.communicate(timeout=120)
        assert p.returncode == 0, err
    elapsed = time.monotonic() - start
    print(f"Cold sync wall {elapsed:.3f} s, {(LOCAL + 6) / MIB / elapsed:.2f} MiB/s for local payload")
    assert document("list")["packs"][0]["cached"] == 2
    assert Path("tree/lib1/model/optional").read_bytes() == b"prefer"
    marker = Path("tree/lib1/model/large").stat()
    assert marker.st_mode & 0o7777 == (0o1000 if LINUX else 0)
    if not LINUX:
        import stat
        assert marker.st_flags & stat.UF_NODUMP
    sp.run(["cmp", "source/local", "tree/lib1/model/local"], check=True)
    Path("tree/lib1/model/local").write_bytes(b"damaged")
    assert document("list")["packs"][0]["stale"] == 1
    assert any(f["cache"] == "stale" for f in document("ls", "model")["files"])


def interrupt(counters):
    Path("partial").mkdir()
    sparse("partial/file", PARTIAL_MIB * MIB)
    for sig in (signal.SIGINT, signal.SIGKILL):
        count = counters()[1]
        with process(CLI, "upload", "lib1", "partial", "partial", "--max-rate", "128") as p:
            wait_for(lambda: counters()[1] > count + 6)
            p.send_signal(sig)
            _, err = p.communicate(timeout=10)
            if sig == signal.SIGINT:
                assert p.returncode == 1 and "Interrupted" in err, err
                assert document("status", "lib1")["writer"] is None
            else:
                assert p.returncode == -signal.SIGKILL
                wait_for(lambda: document("status", "lib1")["writer"] is None)
        assert document("gc", "lib1", "--dry-run")["orphan_bytes"] == PARTIAL_MIB * MIB
        row, = document("list")["packs"]
        assert row["name"] == "model" and row["generation"] == 2
    print("SIGINT released the writer and SIGKILL left an expiring lease with no new pack")


def ambiguity(config):
    with target("other", 64 * MIB, 1, 9) as (discover, counters):
        entry = json.loads(run(*discover, "--emit-config"))["targets"]["lib1"]
        assert entry["nsid"] == 1 and counters() == (0, 0, 0)
        config["targets"]["lib2"] = entry
        configure(config)
        run("format", "lib2", "--confirm", NQN)
        run("upload", "lib2", "model", "tiny")
        before = counters()[1:]
        assert len(document("list")["packs"]) == 2
        for cmd in ("verify", "ls", "rm"):
            assert "lib1, lib2" in run(cmd, "model", fail="ambiguous")
        run("get", "model", "ambiguous", fail="ambiguous")
        assert not Path("ambiguous").exists()
        assert document("ls", "model", "--target", "lib2")["files"][0]["placement"] == "remote"
        assert "MiB/s" in run("verify", "model", "--target", "lib2")
        # Corrupt the only data file to make sure verify really checks bytes.
        with open("other", "r+b", buffering=0) as f:
            data_offset = int.from_bytes(os.pread(f.fileno(), 8, 68), "little")
            os.pwrite(f.fileno(), b"x", data_offset)
        run("verify", "model", "--target", "lib2", fail="ChecksumMismatch")
        assert counters()[1:] == before
        Path("corrupt").mkdir()
        Path("corrupt/check").write_bytes(b"keep")
        run("get", "model", "corrupt", "--target", "lib2", "--force", fail="ChecksumMismatch")
        assert list(Path("corrupt").iterdir()) == [Path("corrupt/check")]
        assert Path("corrupt/check").read_bytes() == b"keep"
        del config["targets"]["lib2"]
        configure(config)
    print("Ambiguity, target selection and checksum failure passed")


@contextlib.contextmanager
def reader():
    # Keep one descriptor open across replacement, removal and collection.
    code = """
import os, sys
fd = os.open("tree/lib1/model/large", os.O_RDONLY)
with open("source/large", "rb") as src:
    while data := src.read(1048576):
        assert os.read(fd, len(data)) == data
    assert os.read(fd, 1) == b""
with open("tree/lib1/model/nested/deep/check", "rb") as f:
    assert f.read() == b"123456789"
print("ready", flush=True)
sys.stdin.readline()
with open("source/large", "rb") as f:
    assert os.pread(fd, 4097, 1 << 32) == os.pread(f.fileno(), 4097, 1 << 32)
os.close(fd)
"""
    env = dict(os.environ, LD_PRELOAD=str(BIN / "libmlx-pack.so"))
    with process(sys.executable, "-c", code, env=env) as p:
        assert p.stdout.readline().strip() == "ready", p.stderr.read()
        row, = document("list")["packs"]
        assert row["pins"] == ["a"]
        assert any(h["slot"] == 1 and h["pins"] == 1 for h in document("status", "lib1")["hosts"])
        yield
        _, err = p.communicate("ok\n", timeout=10)
        assert p.returncode == 0, err
    print("Preload byte comparison and read after collection passed")


def replacement(config, counters):
    # A distinct slot allows the original writer to replace and collect
    # while get is still streaming. Only Linux also has the preload reader.
    other = dict(config, host=dict(name="b", slot=3, sync_slot=131))
    env = configure(other, "copy-config")
    duplicate = configure(other, "duplicate")
    with contextlib.ExitStack() as stack:
        with reader() if LINUX else contextlib.nullcontext():
            # For small fixtures, slow only get so control I/O and lease
            # renewal still run at full speed during the four elections.
            bounded = BIG_MIB < 1024
            before, = counters("n" if bounded else "s")
            rate = str(max(1, (BIG_MIB + LOCAL_MIB) // 50)) if bounded else "0"
            p = stack.enter_context(process(CLI, "get", "model", "pinned", "--json",
                                            "--max-rate", rate, env=env))
            wait_for(lambda: counters()[0] > before + 24)
            run("rm", "model", env=duplicate, fail="HostSlotBusy", timeout=3)
            assert "b" in document("list")["packs"][0]["pins"]
            run("upload", "lib1", "model", "tiny")
            assert document("ls", "model")["generation"] == 3
            run("rm", "model", "--target", "lib1")
            run("ls", "model", fail="PackNotFound")
            old, new = document("list")["packs"]
            assert old["state"] == "superseded" and new["state"] == "tombstoned"
            plan = document("gc", "lib1", "--dry-run")
            kept, freed = plan["versions"]
            assert kept["pinned_by"] == ("a" if LINUX else "b") and freed["pinned_by"] is None
            assert plan["file_bytes"] == 16384 and "would free" in run("gc", "lib1", "--dry-run")
            result = run("gc", "lib1")
            assert "kept" in result and "freed" in result
            assert document("list")["packs"] == [old]
        assert document("list")["packs"][0]["pins"] == ["b"]
        assert "kept" in run("gc", "lib1")
        assert p.poll() is None
        counters("n")
        out, err = p.communicate(timeout=600)
        assert p.returncode == 0 and not err, err
        assert json.loads(out)["generation"] == 2
    compare_copy("pinned")
    assert not Path("pinned/check").exists()
    shutil.rmtree("pinned")
    assert document("gc", "lib1", "--dry-run")["file_bytes"] == kept["allocated_bytes"]
    run("gc", "lib1")
    assert not document("list")["packs"]
    print("Get kept the complete old version across replacement, rm and GC, then released its pin")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        os.environ["MLX_PACK_CONFIG"] = str(Path("config").absolute())
        config = dict(tree_root=tmp + "/tree", host=dict(name="a", slot=1, sync_slot=129),
                      local_reserve_gib=0, targets={}, packs={})
        configure(config)
        help_text = run("--help")
        for cmd in ("discover", "format", "hash", "upload", "get", "list", "ls", "status", "verify", "rm", "gc", "sync"):
            assert f"mlx-pack {cmd}" in help_text
        run("gc", "lib1", "--json", fail="Usage")
        hostile_paths(config)
        with target("ns", CAPACITY, 7, 12) as (discover, counters):
            assert document(*discover)["entries"][0]["kind"] is None
            assert counters() == (0, 0, 0)
            assert "empty" in run(*discover, "--probe")
            assert counters() == (1, 0, 0)
            config.update(document(*discover, "--probe", "--emit-config"))
            config["packs"]["model"] = dict(target="lib1", cache_dir=tmp + "/cache", placement=[
                dict(glob="optional", mode="prefer-local"), dict(glob="local", mode="local"),
                dict(glob="**", mode="remote")])
            configure(config)
            uuid = signatures(discover, counters)
            total = source()
            upload(total)
            views(uuid, counters, total)
            copies(total, counters)
            if LINUX:
                space_check()
            sync(config, counters)
            interrupt(counters)
            ambiguity(config)
            replacement(config, counters)
        registry(config)
        writer_failures(config)


if __name__ == "__main__":
    main()
