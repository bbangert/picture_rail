#!/usr/bin/env python3
"""Assemble the corresponding-source bundle and notices for one release file.

WORK is the directory an `ota-build TARGET release` run printed, after
`make -C WORK/SYSTEM/.nerves/artifacts/NAME legal-info`. INPUTS holds the
pinned files listed in source-pins.json; `--gather` fills it.
"""
import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

import driver_sources
from draft_release import PRIVATE
from hardware import verify

HERE = Path(__file__).resolve().parent
CONFIG = json.loads((HERE / "source-pins.json").read_text())
PINS, FORBIDDEN = CONFIG["pins"], set(driver_sources.PINS.values())
SYSTEMS = {"frame156": ("nerves_system_rk3326_frame156", "aarch64_nerves_linux_gnu", "rk915"),
           "pf1007l": ("nerves_system_pf1007l", "armv7_nerves_linux_gnueabihf", "aic8800")}
BUILDROOT = ["buildroot-2026.08.tar.gz", "nerves_system_br-1.35.2.tar"]
TOOLCHAIN = [name for name in PINS if name not in BUILDROOT and not name.endswith(".tar")]
PAYLOAD = (".dtb", ".fw", ".ko", ".img", ".so", ".bin")
WEIGHTS = {"application/priv/yunet/weights.bin", "application/priv/gaic/weights.bin"}
LICENSE_NAMES = re.compile(r"(?i)^(licen[cs]e|copying|notice|copyright|unlicense)")


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def pinned(inputs, name):
    path = inputs / name
    if not path.is_file() or digest(path) != PINS[name]["sha256"]:
        raise ValueError(f"missing or unreviewed input {name}")
    return path


def gather(inputs):
    """Fill INPUTS from local caches, the driver filter and the pinned URLs."""
    inputs.mkdir(parents=True, exist_ok=True)
    downloads = Path(os.environ.get("NERVES_DL_DIR", Path.home() / ".nerves/dl"))
    if not (inputs / "rk915.tar").exists():
        with tempfile.TemporaryDirectory() as tmp:
            driver_sources.prepare(downloads, Path(tmp) / "out")
            for tar in (Path(tmp) / "out").iterdir():
                shutil.copyfile(tar, inputs / tar.name)
    for name, pin in PINS.items():
        path = inputs / name
        local = [downloads / name, Path.home() / ".hex/packages/hexpm" / name]
        if not path.exists():
            found = next((item for item in local if item.is_file()), None)
            if found:
                shutil.copyfile(found, path)
            else:
                request = urllib.request.Request(pin["url"], headers={"User-Agent": "source-bundle"})
                with urllib.request.urlopen(request) as response, path.open("wb") as out:
                    shutil.copyfileobj(response, out)
        pinned(inputs, name)


def copy_tree(source, dest, skip=()):
    for path in sorted(source.rglob("*")):
        relative = path.relative_to(source)
        if relative.parts[0] in skip:
            continue
        if path.is_symlink():
            raise ValueError(f"link in source input {path}")
        if path.is_file():
            (dest / relative).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, dest / relative)
            shutil.copymode(path, dest / relative)


def toolchain(binary, inputs, dest, triple):
    """Keep the toolchain's licences and recipe, and its sources, not its binaries."""
    dest.mkdir(parents=True)
    with tarfile.open(binary) as archive:
        for member in archive:
            name = member.name.split("/", 1)[-1]
            if member.isfile() and (name.startswith("share/licenses/") or name in (
                    "ct-ng.config", "ct-ng.defconfig", "nerves-toolchain.tag")):
                (dest / name).parent.mkdir(parents=True, exist_ok=True)
                (dest / name).write_bytes(archive.extractfile(member).read())
    tag = (dest / "nerves-toolchain.tag").read_text().strip()
    if tag != CONFIG["toolchain"] or triple not in binary.name:
        raise ValueError(f"unreviewed toolchain {binary.name} {tag}")
    for name in TOOLCHAIN:
        shutil.copyfile(pinned(inputs, name), dest / name)


def stage(target, work, inputs, root, licence, notices):
    """Lay the bundle out under ROOT and return the Buildroot package rows."""
    system_name, triple, driver = SYSTEMS[target]
    system = work / system_name
    if (system / "rail-profile").read_text() != "release" or (system / "rootfs_overlay/rail-setup").exists():
        raise ValueError("only a clean release build can be bundled")
    legal, = system.glob(".nerves/artifacts/*/legal-info")
    for name in ("buildroot.config", "manifest.csv", "host-manifest.csv"):
        (root / "buildroot").mkdir(exist_ok=True)
        shutil.copyfile(legal / name, root / "buildroot" / name)
    for name in BUILDROOT:
        shutil.copyfile(pinned(inputs, name), root / "buildroot" / name)
    copy_tree(legal / "licenses", root / "licenses")
    for package in sorted((legal / "sources").iterdir()):
        dest = root / "sources" / package.name
        if package.name == "toolchain-external-custom":
            binary, = package.iterdir()
            toolchain(binary, inputs, root / "toolchain", triple)
        elif package.name.startswith(driver + "-"):
            # The upstream archive carries firmware. Ship the filtered sources.
            dest.mkdir(parents=True)
            shutil.copyfile(pinned(inputs, driver + ".tar"), dest / (driver + ".tar"))
            for patch in package.iterdir():
                if patch.name == "series" or patch.suffix == ".patch":
                    shutil.copyfile(patch, dest / patch.name)
        else:
            copy_tree(package, dest)
    copy_tree(system, root / "system", skip=(".nerves", "_build", "deps", "build.log"))
    app = work / "picture_rail"
    copy_tree(app, root / "application", skip=("_build", "deps"))
    if licence:
        shutil.copyfile(licence, root / "application/LICENSE")
    shipped = {path.name.rsplit("-", 1)[0]
               for path in work.glob(f"_build/{target}_prod/rel/picture_rail/lib/*")}
    for dep in sorted((app / "deps" / target).iterdir()):
        if shipped and dep.name not in shipped:
            continue
        for path in sorted(dep.iterdir()):
            dest = root / "dependencies" / dep.name / path.name
            if LICENSE_NAMES.match(path.name) and path.is_dir():
                copy_tree(path, dest)
            elif LICENSE_NAMES.match(path.name) and path.is_file():
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, dest)
    # The renderer is a precompiled library. Its notices are reviewed per version.
    version = re.search(r'"emerge": \{:hex, :emerge, "([^"]+)"', (app / "mix.lock").read_text())
    renderer = notices / f"emerge-{version[1] if version else 'unknown'}"
    if renderer.is_dir():
        copy_tree(renderer, root / "dependencies/emerge/native")
    with (legal / "manifest.csv").open(newline="") as rows:
        return [(row["PACKAGE"], row["VERSION"], row["LICENSE"]) for row in csv.DictReader(rows)]


def audit(root):
    """Refuse device payloads, owner files and the unfiltered inputs."""
    for path in sorted(root.rglob("*")):
        name = path.relative_to(root).as_posix()
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ValueError(f"unexpected entry {name}")
        if any(item in "/" + name.lower() for item in PRIVATE):
            raise ValueError(f"private entry {name}")
        if path.is_file():
            if name.endswith(PAYLOAD) and name not in WEIGHTS:
                raise ValueError(f"binary payload {name}")
            if re.search(r"nerves_toolchain_[^/]*\.tar", name) or digest(path) in FORBIDDEN:
                raise ValueError(f"unfiltered input {name}")


def members(path):
    """A file's bytes, and the bytes of each file inside it when it is a tar."""
    yield path.name, path.read_bytes()
    if tarfile.is_tarfile(path):
        with tarfile.open(path) as archive:
            for member in archive:
                if member.isfile():
                    yield f"{path.name}:{member.name}", archive.extractfile(member).read()


def scan_owner(root, blobs):
    """Local check that no complete owner payload is in the bundle, even nested."""
    for path in sorted(root.rglob("*")):
        if path.is_file():
            for name, data in members(path):
                if any(blob in data for blob in blobs):
                    raise ValueError(f"owner payload in {path.relative_to(root)} ({name})")


def holds(target, root):
    found = list(CONFIG["holds"].get(target, [])) + list(CONFIG["holds"].get("all", []))
    if not (root / "application/LICENSE").is_file():
        found.append("Picture Rail has no licence of its own, so nobody else may redistribute it.")
    if not (root / "dependencies/emerge/native").is_dir():
        found.append("No reviewed notices for this version of the Emerge renderer (release/notices).")
    return found


def asset(target, work):
    """The release file's name without its version, as draft_release expects it."""
    if target == "pf1007l":
        return target
    baseline = work / "overlay/etc/rail/baseline.id"
    return "rk3326_frame156-" + (baseline.read_text().strip() if baseline.is_file() else "candidate")


def notice(name, root, packages, held):
    def first(path):
        return path.read_text(errors="replace").strip() if path.is_file() else ""

    lines = [f"Picture Rail, {name}", "",
             f"The complete corresponding source for {name}.fw, with every licence text,",
             f"patch, configuration and build script, is {name}-source.tar.xz in this release.",
             "The paths below are inside that archive.", ""]
    if held:
        lines += ["NOT CLEARED FOR DISTRIBUTION:"] + ["  - " + item for item in held] + [""]
    own = [line.strip() for line in first(root / "application/LICENSE").splitlines() if line.strip()]
    lines += ["Picture Rail itself (application/LICENSE): " +
              (", ".join(own[:2]) if own else "no licence granted"), "",
              "System packages (licenses/PACKAGE, sources/PACKAGE):"]
    lines += [f"  {package} {ver}: {licence}" for package, ver, licence in packages
              if package != "toolchain-external-custom"]
    lines += ["", "C library and compiler runtime (toolchain/): glibc 2.43, LGPL-2.1-or-later;",
              "  libgcc, libstdc++, libatomic, libgomp and libgfortran from GCC 15.3.0,",
              "  GPL-3.0-or-later with the GCC Runtime Library Exception.", "",
              "Erlang and Elixir packages (dependencies/NAME):"]
    lines += ["  " + path.name for path in sorted((root / "dependencies").iterdir())]
    lines += ["", "Emerge's renderer is a precompiled library. The Rust crates, Skia and the",
              "libraries built into it are listed in dependencies/emerge/native/crates.json,",
              "with their licence texts beside it. It includes the Rust standard library",
              "(MIT OR Apache-2.0).",
              "Portions of this software are copyright (c) The FreeType Project",
              "(www.freetype.org). All rights reserved.",
              "This software is based in part on the work of the Independent JPEG Group."]
    for title, path in (("Emerge", "dependencies/emerge/NOTICE"),
                        ("Fonts", "application/priv/fonts/README.md"),
                        ("Face detection model", "application/priv/yunet/LICENSE"),
                        ("Cropping model", "application/priv/gaic/LICENSE")):
        lines += ["", f"{title} ({path}):", "", first(root / path)]
    return "\n".join(lines) + "\n"


def pack(root, output):
    """Write a reproducible archive: sorted, without owners or times."""
    plain = output.with_suffix("")
    with tarfile.open(plain, "w", format=tarfile.PAX_FORMAT) as archive:
        for path in sorted(root.rglob("*")):
            info = archive.gettarinfo(path, (Path(root.name) / path.relative_to(root)).as_posix())
            info.uid = info.gid = info.mtime = 0
            info.uname = info.gname = ""
            info.mode = 0o755 if info.isdir() or info.mode & 0o100 else 0o644
            if info.isfile():
                info.pax_headers, info.linkname, info.type = {}, "", tarfile.REGTYPE
                with path.open("rb") as stream:
                    archive.addfile(info, stream)
            else:
                archive.addfile(info)
    subprocess.run(["xz", "-T4", "-6", "-f", plain], check=True)


def update_notice(path, target, text):
    """One section per target in the release's single NOTICE.txt."""
    mark = "==== {} ====\n"
    sections = dict(re.findall(r"==== (\S+) ====\n(.*?)(?=\n==== \S+ ====\n|\Z)",
                               path.read_text() if path.exists() else "", re.S))
    sections[target] = text
    path.write_text("\n".join(mark.format(key) + sections[key] for key in sorted(sections)))


def build(target, version, work, inputs, output, licence, review=False, blobs=(),
          notices=HERE.parent / "release/notices"):
    name = f"{asset(target, work)}-{version}"
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        root = Path(tmp) / (name + "-source")
        root.mkdir()
        packages = stage(target, work, inputs, root, licence, notices)
        audit(root)
        scan_owner(root, blobs)
        held = holds(target, root)
        if name.startswith("rk3326_frame156-candidate"):
            held.append("This is a candidate build without a reviewed baseline.")
        if held and not review:
            raise ValueError("held: " + " ".join(held))
        text = notice(name, root, packages, held)
        (root / "NOTICE.txt").write_text(text)
        archive = output / (name + "-source" + (".review" if held else "") + ".tar.xz")
        pack(root, archive)
    if not held:
        update_notice(output / "NOTICE.txt", target, text)
    return archive, held


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", choices=SYSTEMS)
    parser.add_argument("version")
    parser.add_argument("work", type=Path)
    parser.add_argument("--inputs", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--gather", action="store_true", help="fetch and verify the pinned inputs first")
    parser.add_argument("--review", action="store_true",
                        help="write a .review archive for inspection while holds remain")
    parser.add_argument("--owner", nargs=2, metavar=("IDENTITY", "DIRECTORY"), action="append",
                        default=[], help="byte-scan for this owner's hardware files (local only)")
    args = parser.parse_args()
    if args.gather:
        gather(args.inputs)
    blobs = {data for identity, directory in args.owner
             for data in verify(directory, identity).values()}
    licence = HERE.parent / "LICENSE"
    args.output.mkdir(parents=True, exist_ok=True)
    archive, held = build(args.target, args.version, args.work.resolve(strict=True), args.inputs,
                          args.output, licence if licence.is_file() else None, args.review, blobs)
    for item in held:
        print("HOLD:", item, file=sys.stderr)
    print(digest(archive), archive)


if __name__ == "__main__":
    main()
