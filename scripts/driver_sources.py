"""Prepare deterministic driver source inputs for offline rebuild and review."""
import hashlib
from pathlib import Path
import sys
import tarfile

PINS = {
    "rk915": "ccb2d534a3c0852f5de08965c3182e83d880c9ff80b79a68d78b6ea90b9bc1de",
    "aic8800": "0ab4fdc48395947a906844ef5b696256a390afbb2304f87ba9e0c08fea4c60c8",
}


def allowed(package, path):
    if path in {"LICENSE", "debian/copyright"}:
        return True
    if package == "rk915":
        return path in {"Makefile", "Kconfig"} or path.startswith(("inc/", "src/", "shared/"))
    return path.startswith("src/SDIO/driver_fw/driver/aic8800/")


def prepare(downloads, destination):
    destination.mkdir(exist_ok=False)
    for package, pin in PINS.items():
        source, = (downloads / package).glob(f"{package}-*.tar.gz")
        if hashlib.sha256(source.read_bytes()).hexdigest() != pin:
            raise ValueError(f"unreviewed source {package}")
        output = destination / f"{package}.tar"
        with tarfile.open(source) as src, tarfile.open(output, "x") as dest:
            for member in sorted(src, key=lambda item: item.name):
                if not member.isfile():
                    continue
                name = member.name.split("/", 1)[1]
                if not allowed(package, name):
                    continue
                if ".." in Path(name).parts or name.startswith("/") or name.endswith((".bin", ".fw", ".ko", ".o")):
                    raise ValueError(name)
                with src.extractfile(member) as data:
                    if b"\0" in data.read():
                        raise ValueError(name)
                    data.seek(0)
                    info = tarfile.TarInfo(name)
                    info.size = member.size
                    dest.addfile(info, data)
        print(hashlib.sha256(output.read_bytes()).hexdigest(), output.name)


if __name__ == "__main__":
    prepare(*map(Path, sys.argv[1:]))
