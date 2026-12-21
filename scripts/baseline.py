"""Generate the FRAME156 baseline from a fully built, isolated system."""
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys

from hardware import PROFILES


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def inventory(root):
    if not root.is_dir():
        raise ValueError("missing baseline directory")
    return {str(p.relative_to(root)): {"link": str(p.readlink())} if p.is_symlink()
            else digest(p) for p in sorted(root.rglob("*")) if p.is_symlink() or p.is_file()}


def descriptor(system, build):
    kernel = build / "build/linux-7.1.2"
    modules = inventory(build / "target/lib/modules")
    for name in ["rk915.ko", "silead.ko", "modules.dep"]:
        if not any(Path(key).name == name for key in modules):
            raise ValueError(f"missing {name}")
    dts = inventory(system / "dts")
    if not dts:
        raise ValueError("no device tree inputs")
    report = subprocess.check_output(["unsquashfs", "-s", build / "images/rootfs.squashfs"],
                                     text=True)
    compression, = [line.split()[1] for line in report.splitlines() if line.startswith("Compression ")]
    data = dict(schema=1, platform="rk3326_frame156", image=digest(build / "images/Image"),
                kernel=(kernel / "include/config/kernel.release").read_text().strip(),
                config=digest(kernel / ".config"), symbols=digest(kernel / "Module.symvers"),
                modules=modules, dts=dts, compression=compression,
                layout=inventory(system / "fwup_include"),
                boot={name: digest(system / name) for name in
                      ["post-createfs.sh", "scripts/rk-images.py", "scripts/rk-resource.py"]},
                profiles={key: value["rk-kernel.dtb"] for key, value in PROFILES.items()
                          if key.startswith("frame156/")})
    return json.dumps(data, sort_keys=True, separators=(",", ":")).encode()


def install(system, build, reviewed, overlay):
    expected = descriptor(system, build)
    if (reviewed / "baseline.json").read_bytes() != expected:
        raise ValueError("baseline mismatch, reinstall required")
    overlay.mkdir(parents=True, exist_ok=False)
    (overlay / "baseline.json").write_bytes(expected)
    (overlay / "baseline.id").write_text(sha256(expected).hexdigest() + "\n")


if __name__ == "__main__":
    system, build, output = map(Path, sys.argv[1:])
    with output.open("xb") as out:
        out.write(descriptor(system, build))
