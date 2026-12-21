"""Check an approved release directory locally, optionally create and read back a draft."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import zipfile

from release_inventory import inspect

REPO = "bbangert/picture_rail"


def meta(image, key):
    return subprocess.check_output(["fwup", "-m", "-i", image, "--metadata-key", "meta-" + key],
                                   text=True).strip()


PRIVATE = ("/.ssh", "authorized_keys", "id_ed25519", "id_rsa", "ssh_host_", "rail-setup",
           "/backups/", "rk-kernel.dtb", "/owner/", "lib/firmware/silead/", "lib/firmware/rockchip/",
           "lib/firmware/aic8800")


def check_sources(path):
    """Refuse a source bundle that names owner or device files."""
    with tarfile.open(path) as bundle:
        for member in bundle:
            name = "/" + member.name.lower()
            if not (member.isfile() or member.isdir()) or any(item in name for item in PRIVATE):
                raise ValueError(f"private or unexpected source entry {member.name}")


def check_baseline(image, target):
    """A FRAME156 file must require the baseline its name gives."""
    if target != "pf1007l":
        with zipfile.ZipFile(image) as archive:
            if target.removeprefix("rk3326_frame156-").encode() not in archive.read("meta.conf"):
                raise ValueError("baseline does not match the asset name")


def verify(folder, approval):
    version = approval["version"]
    if not re.fullmatch(r"(?:0|[1-9]\d*)(?:\.(?:0|[1-9]\d*)){2}", version):
        raise ValueError("stable SemVer required")
    expected = {"NOTICE.txt"}
    images = sorted(folder.glob("*.fw"))
    if not images:
        raise ValueError("empty release")
    for image in images:
        target = image.name.removesuffix(f"-{version}.fw")
        if not re.fullmatch(r"pf1007l|rk3326_frame156-[a-f0-9]{64}", target):
            raise ValueError("unexpected target")
        platform, arch = ("pf1007l", "arm") if target == "pf1007l" else ("rk3326_frame156", "aarch64")
        inspect(image, "pf1007l" if target == "pf1007l" else "frame156")
        if [meta(image, key) for key in ("product", "version", "platform", "architecture")] != [
                "picture_rail", version, platform, arch]:
            raise ValueError("asset identity mismatch")
        check_baseline(image, target)
        check_sources(folder / f"{target}-{version}-source.tar.xz")
        expected.update([image.name, f"{target}-{version}-source.tar.xz"])
    if expected != {p.name for p in folder.iterdir()}:
        raise ValueError("unexpected or missing assets")
    hashes = {}
    for name in expected:
        path = folder / name
        if not path.is_file() or path.is_symlink() or path.stat().st_size == 0:
            raise ValueError("invalid release member")
        with path.open("rb") as stream:
            hashes[name] = hashlib.file_digest(stream, "sha256").hexdigest()
    if approval != dict(version=version, licenses=True, hardware=True, recovery=True,
                        owner_approved=True, hashes=hashes):
        raise ValueError("missing clearance or unapproved contents")
    return "v" + version, sorted(expected)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--approval", type=Path, required=True)
    parser.add_argument("--create-draft", action="store_true")
    args = parser.parse_args()
    approval = json.loads(args.approval.read_text())
    tag, files = verify(args.folder, approval)
    if args.create_draft:
        subprocess.run(["gh", "release", "create", tag, "--repo", REPO, "--draft",
                        "--verify-tag", "--title", tag, "--notes", "Pending independent verification",
                        *[args.folder / name for name in files]], check=True)
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(["gh", "release", "download", tag, "--repo", REPO, "--dir", tmp], check=True)
            verify(Path(tmp), approval)
