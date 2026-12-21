"""Structural preflight for a release candidate."""
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

from hardware import PROFILES


def check_entries(image, listing):
    inventories = {"etc/rail/" + key + ".sha256": files for key, files in PROFILES.items()}
    directories = {str(parent) for name in inventories for parent in Path(name).parents}
    paths = set()
    for line in listing.splitlines():
        fields = line.split(maxsplit=5)
        if len(fields) != 6 or not fields[5].startswith("squashfs-root"):
            raise ValueError("unexpected SquashFS listing")
        kind = line[0]
        name = fields[5].removeprefix("squashfs-root/")
        if kind == "-":
            paths.add(fields[5])
        if kind == "d" and name in directories:
            continue
        if name in inventories and kind == "-":
            expected = "".join(f"{digest}  {path}\n" for path, (_, digest) in inventories[name].items()
                               if path.startswith("lib/")).encode()
            if int(fields[2]) != len(expected) or subprocess.check_output(
                    ["unsquashfs", "-cat", image, name]) != expected:
                raise ValueError(f"incorrect hardware inventory {name}")
            continue
        if name.startswith(("etc/rail/frame156", "etc/rail/pf1007l")):
            raise ValueError(f"unexpected hardware inventory {name}")
        if name.startswith("lib/firmware/"):
            if kind == "d" and name in {"lib/firmware/silead", "lib/firmware/rockchip", "lib/firmware/aic8800_fw"}:
                continue
            if kind != "-" or name not in {"lib/firmware/regulatory.db", "lib/firmware/regulatory.db.p7s"}:
                raise ValueError(f"unexpected firmware {name}")
        entry = fields[5].lower()
        if any(item in entry for item in (
            "/pf1007l-emmc-install", "/.ssh", "authorized_keys", "id_ed25519", "id_rsa", "ssh_host_",
            "nerves_pack-", "/rail-setup", "/backups/",
            "rk-kernel.dtb", "/gsl1680", "/gsl3676", "/rk915_", "/aic8800dc/", "/owner/"
        )):
            raise ValueError(f"private or unexpected entry {entry}")
    return paths


def check_config(image, paths):
    """Every build runs SSH with the frame's own key. A developer build also
    carries its builder's keys and takes firmware uploads, in the release's
    configuration, which is where to look for them."""
    configs = [path for path in paths
               if path.startswith("squashfs-root/srv/erlang/releases/") and path.endswith("/sys.config")]
    if len(configs) != 1:
        raise ValueError("expected one release configuration")
    config = subprocess.check_output(
        ["unsquashfs", "-cat", image, configs[0].removeprefix("squashfs-root/")])
    for item in (b"ssh_authorized_keys", b"ssh_firmware_upload", b"authorized_keys",
                 b"ssh-ed25519 ", b"ssh-rsa ", b"ecdsa-sha2-"):
        if item in config:
            raise ValueError("developer SSH configuration")


def check_profiles(paths, target):
    prefix = "squashfs-root/etc/rail/"
    expected = {prefix + key + ".sha256" for key in PROFILES if key.startswith(target + "/")}
    actual = {path for path in paths if path.startswith((prefix + "frame156/", prefix + "pf1007l/"))}
    if not expected or expected != actual:
        raise ValueError("incomplete or mismatched hardware inventory")


def inspect(path, expected_target=None):
    with zipfile.ZipFile(path) as archive:
        # lib/picture_rail/ota/releases.ex refuses a larger download.
        if Path(path).stat().st_size > 256 * 1024 * 1024:
            raise ValueError("oversized firmware")
        if archive.namelist() != ["meta.conf", "data/rootfs.img"]:
            raise ValueError("unexpected firmware members")
        if archive.getinfo("meta.conf").file_size > 65536:
            raise ValueError("oversized metadata")
        if archive.getinfo("data/rootfs.img").file_size > 512 * 1024 * 1024:
            raise ValueError("oversized payload")
        subprocess.run(["fwup", "-V", "-i", path], check=True)
        metadata = subprocess.check_output(["fwup", "-m", "-i", path], text=True)
        platforms = [line.split("=", 1)[1] for line in metadata.splitlines()
                     if line.startswith("meta-platform=")]
        target = {"rk3326_frame156": "frame156", "pf1007l": "pf1007l"}.get(
            platforms[0] if len(platforms) == 1 else None)
        if not target or (expected_target and target != expected_target):
            raise ValueError("unexpected firmware platform")
        tasks = subprocess.check_output(["fwup", "-l", "-i", path], text=True).splitlines()
        if sorted(tasks) != ["stage.a", "stage.b"]:
            raise ValueError("unexpected task list")
        with tempfile.TemporaryDirectory() as work:
            image = archive.extract("data/rootfs.img", work)
            listing = subprocess.check_output(["unsquashfs", "-ll", image], text=True)
            paths = check_entries(image, listing)
            check_profiles(paths, target)
            check_config(image, paths)
            if "squashfs-root/etc/erlinit.config" not in paths:
                raise ValueError("not a Nerves rootfs")
            for required in ("usr/sbin/rail-storage", "usr/sbin/rail-firmware",
                             "lib/firmware/regulatory.db",
                             "srv/erlang/lib/nerves_github_updater-0.3.2/ebin/nerves_github_updater.app"):
                if "squashfs-root/" + required not in paths:
                    raise ValueError(f"missing {required}")
            if not any(p.endswith("/ebin/Elixir.PictureRail.OTA.Installer.beam") for p in paths):
                raise ValueError("missing OTA installer")
            # Every build has the SSH server and the frame's own key. Only a
            # developer build (nerves_pack) carries anybody else's.
            if not any(p.endswith("/ebin/Elixir.PictureRail.SSHAccess.beam") for p in paths):
                raise ValueError("missing SSH access")


if __name__ == "__main__":
    inspect(Path(sys.argv[1]))
