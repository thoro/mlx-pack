"""Measure one CLI at a time against the loopback target built by test.sh."""
import os
from pathlib import Path
import resource
import subprocess
import sys
import tempfile
import time

import cli


def cpu():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def measure(*args):
    before = cpu()
    start = time.monotonic()
    p = subprocess.run([cli.CLI, *args], capture_output=True, text=True, timeout=600)
    elapsed = time.monotonic() - start
    used = cpu() - before
    assert p.returncode == 0, p
    print(f"{args[0]} {elapsed:.3f} s, {1024 / elapsed:.2f} MiB/s, {used:.3f} CPU s/GiB")
    if output := (p.stderr or p.stdout).strip():
        print(output.splitlines()[-1])


if __name__ == "__main__":
    if len(sys.argv) > 1:
        cli.CLI = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        os.environ["MLX_PACK_CONFIG"] = str(Path("config").absolute())
        Path("cache").mkdir()
        Path("source").mkdir()
        # Populate every page so cold sync and upload both copy real bytes.
        with open("source/file", "wb") as file:
            block = bytes(range(256)) * 4096
            for _ in range(1024):
                file.write(block)
        with cli.target("ns", 1152 * cli.MIB, 7, 12) as (discover, _):
            config = dict(tree_root=tmp + "/tree", host=dict(name="a", slot=1),
                          local_reserve_gib=0, targets={}, packs={})
            cli.configure(config)
            config.update(cli.document(*discover, "--emit-config", "--probe"))
            config["packs"]["model"] = dict(target="lib1", cache_dir=tmp + "/cache",
                                           placement=[dict(glob="**", mode="local")])
            cli.configure(config)
            cli.run(*cli.FORMAT)
            measure("upload", "lib1", "model", "source")
            measure("verify", "model")
            if cli.LINUX:
                measure("sync")
                subprocess.run(["cmp", "source/file", "tree/lib1/model/file"], check=True)
            measure("get", "model", "local")
            subprocess.run(["cmp", "source/file", "local/file"], check=True)
