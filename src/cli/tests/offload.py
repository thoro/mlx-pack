"""End-to-end source, manifest, lease, rate and pinned readback checks."""
import ctypes
import hashlib
import json
import mmap
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time

from cli import (BIN, CLI, FORMAT, LINUX, MIB, configure, document, fields,
                 process, run, target, wait_for)


def residency(path, prepare=False):
    # The suite's TMPDIR may be tmpfs. Use a disk-backed source under /tmp.
    with path.open("rb") as file:
        fd = file.fileno()
        if prepare:
            os.fsync(fd)
            os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        with mmap.mmap(fd, 0, access=mmap.ACCESS_COPY) as mapping:
            addr = ctypes.addressof(ctypes.c_char.from_buffer(mapping))
            count = (len(mapping) + mmap.PAGESIZE - 1) // mmap.PAGESIZE
            vec = ctypes.create_string_buffer(count)
            assert ctypes.CDLL(None).mincore(ctypes.c_void_p(addr), len(mapping), vec) == 0
            return bytes(x & 1 for x in vec.raw)


def window(label, counters):
    # Include traffic on every queue, even lease renewal and LBA padding.
    before = counters("b")
    start = time.monotonic()
    time.sleep(10)
    after = counters("b")
    elapsed = time.monotonic() - start
    delta = [a - b for a, b in zip(after, before)]
    rate = sum(delta) / MIB / elapsed
    print(f"{label} read {delta[0]} wrote {delta[1]} bytes in {elapsed:.3f} s, {rate:.4f} MiB/s")
    assert elapsed >= 10 and 0 < rate <= 1.05
    return delta


def check_result(doc, rows, status=None, path=None):
    fields(doc, "target name generation files ok failed missing extra bytes_ok")
    assert (doc["target"], doc["name"], doc["generation"]) == ("lib1", "folder", 2)
    expected = [dict(row, status=status if row["path"] == path else "ok") for row in rows]
    if status == "missing":
        expected.append(dict(path=path, status=status, sha256=None, size_bytes=0))
    assert doc["files"] == sorted(expected, key=lambda row: row["path"]), doc
    for key in ("ok", "failed", "missing", "extra"):
        assert doc[key] == sum(row["status"] == key for row in expected)
    assert doc["bytes_ok"] == sum(row["size_bytes"] for row in expected if row["status"] == "ok")


def compare(rows, upload, verify, lines, counters):
    # Binary markers, CRLF, blank lines, an ordinary ./ prefix and no final newline.
    alternate = ["\r\n", lines[0][:64].upper() + " *./" + lines[0][66:], *lines[1:]]
    Path("alternate").write_text("".join(alternate).rstrip("\n"))
    before = counters("b")[0]
    check_result(json.loads(run(*verify, "--against", "alternate", "--json")), rows)
    # A single payload pass plus headers, the small table and pin metadata.
    size = sum(row["size_bytes"] for row in rows)
    assert size <= counters("b")[0] - before < size + MIB
    check_result(json.loads(run(*verify, "--json")), rows)
    assert "bytes ok" in run(*verify, "--against", "manifest")
    run("verify", "folder", "--against", "manifest", fail="Usage")
    run(*verify, "--sha256", fail="Usage")
    for bad, error in [(lines[0] * 2, "DuplicatePath"), ("junk", "InvalidSha256List"),
                       ("0" * 64 + "  ../escape\n", "InvalidSha256List")]:
        Path("invalid").write_text(bad)
        run(*verify, "--against", "invalid", fail=error)
        run(*upload, "--sha256-list", "invalid", fail=error)

    for label, name, changed in (
        ("failed", "a large", [lines[0], "0" * 64 + lines[1][64:], *lines[2:]]),
        ("missing", "absent", [*lines, "1" * 64 + " *absent\n"]),
        ("extra", rows[0]["path"], lines[1:]),
    ):
        Path("changed").write_text("".join(changed))
        p = sp.run([CLI, *verify, "--against", "changed", "--json"],
                   text=True, capture_output=True, timeout=30)
        assert p.returncode == 1 and "VerificationFailed" in p.stderr, p
        check_result(json.loads(p.stdout), rows, label, name)
        start = time.monotonic()
        run(*upload, "--sha256-list", "changed",
            fail="Sha256Mismatch" if label == "failed" else "Sha256PathMismatch")
        if label == "failed":
            # 5 s election plus reading and writing 12 MiB at configured 8 MiB/s.
            assert time.monotonic() - start >= 7.875
        assert document("ls", "folder")["generation"] == 2

    # A CRC failure is fatal even without a manifest. Report the actual digest.
    with open("ns", "r+b", buffering=0) as backing:
        start = int.from_bytes(os.pread(backing.fileno(), 8, 68), "little")
        byte = os.pread(backing.fileno(), 1, start)
        os.pwrite(backing.fileno(), bytes([byte[0] ^ 1]), start)
        p = sp.run([CLI, *verify, "--json"], capture_output=True, text=True, timeout=30)
        assert p.returncode == 1 and "VerificationFailed" in p.stderr, p
        result = json.loads(p.stdout)
        assert result["failed"] == 1 and result["files"][0]["status"] == "failed"
        assert result["files"][0]["sha256"] != rows[0]["sha256"]
    print("Manifest comparison, publication refusal and CRC corruption checks passed")


def offload(root, config, counters):
    data = os.urandom(12 * MIB + 333)
    files = {"a large": data, "nested/deep/file": b"123456789", "empty": b"",
             "back\\slash": b"test", "line\nbreak": b"\x00\x01", " trailing ": b"ok"}
    for name, content in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
    rows = [dict(path=name, size_bytes=len(content), sha256=hashlib.sha256(content).hexdigest())
            for name, content in sorted(files.items())]
    size = sum(map(len, files.values()))
    upload = ["upload", "lib1", "folder", root]
    verify = ["verify", "folder", "--sha256", "--target", "lib1"]
    standalone = os.environ.copy()
    standalone.pop("MLX_PACK_CONFIG")
    manifest = run("hash", root, env=standalone)
    if LINUX:
        reference = sp.check_output(["sha256sum", "--", *sorted(files)], cwd=root, text=True)
        assert manifest == reference, (manifest, reference)
    else:
        injected = dict(os.environ, DYLD_INSERT_LIBRARIES=str(BIN / "nocache.dylib"))
        run("hash", root, env=injected, fail="CacheBypassFailed")
        run(*upload, env=injected, fail="CacheBypassFailed")
        assert not document("list")["packs"]
        print("Both commands stopped on an injected F_NOCACHE failure")
    Path("manifest").write_text(manifest)
    link = root / "link"
    link.symlink_to("empty")
    run("hash", root, fail="UnsupportedFile")
    run(*upload, fail="UnsupportedFile")
    link.unlink()
    if LINUX:
        # Idle warm pages can be reclaimed independently during the 40 s run.
        # Start cold and compare the entire residency bitmap, including mid-upload.
        cold = residency(root / "a large", prepare=True)
        assert not any(cold), "need a disk-backed /tmp for mincore"
    start = time.monotonic()
    doc = json.loads(run("hash", root, "--max-rate", "4", "--json"))
    assert time.monotonic() - start >= 2.85
    assert doc == dict(files=rows, total_files=len(rows), total_bytes=size)
    if LINUX:
        assert residency(root / "a large") == cold
    print("Nested hash, escaped paths, empty file, JSON totals and local read rate passed")

    # Override a faster host cap. Start after election and metadata scans.
    before = counters("b")
    start = time.monotonic()
    with process(CLI, *upload, "--sha256-list", "manifest", "--max-rate", "1") as writer:
        wait_for(lambda: counters("b")[1] > before[1] + 65536)
        read, written = window("upload", counters)
        assert written > MIB
        if LINUX:
            assert residency(root / "a large") == cold
        wait_for(lambda: counters("b")[0] > before[0] + 2 * MIB, seconds=30)
        # Break a data PDU, forcing readback to spend credit on its replay.
        assert counters("x") == (0,)
        read, written = window("readback with retry", counters)
        assert read > 8 * MIB and counters("X") == (1,)
        _, err = writer.communicate(timeout=30)
        assert writer.returncode == 0 and "Sealed folder generation 2" in err, err
    elapsed = time.monotonic() - start
    assert elapsed >= 5 + (3 * size / MIB - 0.125), elapsed
    print(f"Upload wall {elapsed:.3f} s including election, source, writes and readback")
    if LINUX:
        assert residency(root / "a large") == cold
        print(f"mincore unchanged across hash and upload, {sum(cold)}/{len(cold)} pages resident")

    # The configured limit also applies to SHA verification. Observe the pin
    # after measuring to keep the separate list command out of the byte count.
    capped = configure(dict(config, host=dict(config["host"], max_rate_mib_s=1)), "capped")
    with process(CLI, *verify, "--against", "manifest", "--json", env=capped) as verifier:
        read, written = window("verify --sha256", counters)
        assert read > 8 * MIB
        assert document("list")["packs"][0]["pins"] == ["a"]
        run(*verify, fail="HostSlotBusy")
        out, err = verifier.communicate(timeout=20)
        assert verifier.returncode == 0, err
        check_result(json.loads(out), rows)
    assert document("list")["packs"][0]["pins"] == []
    compare(rows, upload, [*verify, "--max-rate", "0"], manifest.splitlines(keepends=True), counters)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory(dir="/tmp" if LINUX else None) as src:
        os.chdir(tmp)
        os.environ["MLX_PACK_CONFIG"] = str(Path("config").absolute())
        config = dict(host=dict(name="a", slot=1, max_rate_mib_s=8), targets={}, packs={})
        configure(config)
        with target("ns", 96 * MIB, 7, 12) as (discover, counters):
            config.update(document(*discover, "--emit-config", "--probe"))
            configure(config)
            run(*FORMAT)
            offload(Path(src), config, counters)
