#!/usr/bin/env python3
"""Assemble the corresponding-source bundle and notices for one release file.

WORK is the directory an `ota-build TARGET release --keep-work` run printed, after
`make -C WORK/SYSTEM/.nerves/artifacts/NAME legal-info`. INPUTS holds the
pinned files listed in source-pins.json; `--gather` fills it.
"""
import argparse
import bz2
import csv
import gzip
import hashlib
import io
import json
import lzma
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
DRIVERS = ["rk915.tar", "aic8800.tar"]
TOOLCHAIN = [name for name in PINS if name not in BUILDROOT + DRIVERS]
PAYLOAD = (".dtb", ".fw", ".ko", ".img", ".so", ".bin")
PACKED = (".gz", ".xz", ".bz2", ".zst", ".lz4")
WEIGHTS = {"application/priv/yunet/weights.bin", "application/priv/gaic/weights.bin"}
LICENSE_NAMES = re.compile(r"(?i)^(licen[cs]e|copying|notice|copyright|unlicense)")
# Upstream archives under these are pinned by hash, so their members are not name-checked.
UPSTREAM = ("sources/", "toolchain/", "buildroot/")
ELIXIR = ("elixir", "eex", "iex", "logger", "mix")
ELF = b"\x7fELF"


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
    if not all((inputs / name).is_file() for name in DRIVERS):
        # Needs both upstream driver archives in the Nerves download directory.
        with tempfile.TemporaryDirectory() as tmp:
            driver_sources.prepare(downloads, Path(tmp) / "out")
            for name in DRIVERS:
                shutil.copyfile(Path(tmp) / "out" / name, inputs / name)
    for name, pin in PINS.items():
        path = inputs / name
        if not path.is_file():
            hex_home = Path(os.environ.get("HEX_HOME", Path.home() / ".hex"))
            local = [downloads / name, hex_home / "packages/hexpm" / name]
            found = next((item for item in local if item.is_file()), None)
            partial = inputs / (name + ".part")
            if found:
                shutil.copyfile(found, partial)
            elif "url" in pin:
                request = urllib.request.Request(pin["url"], headers={"User-Agent": "source-bundle"})
                with urllib.request.urlopen(request, timeout=60) as response, partial.open("wb") as out:
                    shutil.copyfileobj(response, out)
            else:
                raise ValueError(f"no source for input {name}")
            # Only a file that matches its pin gets the final name.
            if digest(partial) != pin["sha256"]:
                partial.unlink()
                raise ValueError(f"unreviewed input {name}")
            partial.rename(path)
        pinned(inputs, name)


def copy_tree(source, dest, skip=(), programs=True):
    for path in sorted(source.rglob("*")):
        relative = path.relative_to(source)
        if relative.parts[0] in skip:
            continue
        if path.is_symlink():
            raise ValueError(f"link in source input {path}")
        if path.is_file():
            if not programs:
                with path.open("rb") as stream:
                    if stream.read(4) == ELF:
                        continue
            (dest / relative).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, dest / relative)
            shutil.copymode(path, dest / relative)


def toolchain(binary, inputs, dest, triple):
    """Keep the toolchain's licences and recipe, and its sources, not its binaries."""
    if digest(binary) != CONFIG["toolchains"].get(triple):
        raise ValueError(f"unreviewed toolchain {binary.name}")
    dest.mkdir(parents=True)
    with tarfile.open(binary) as archive:
        for member in archive:
            name = member.name.split("/", 1)[-1]
            if member.isfile() and ".." not in Path(name).parts and (
                    name.startswith("share/licenses/") or
                    name in ("ct-ng.config", "ct-ng.defconfig", "nerves-toolchain.tag")):
                (dest / name).parent.mkdir(parents=True, exist_ok=True)
                (dest / name).write_bytes(archive.extractfile(member).read())
    for name in TOOLCHAIN:
        shutil.copyfile(pinned(inputs, name), dest / name)


def hex_packages(app, target, work, held):
    """Name, version, licences and directory of each package in the firmware."""
    libs = sorted(work.glob(f"_build/{target}_prod/rel/picture_rail/lib/*"))
    if not libs:
        held.append("The firmware was not built, so the packages inside it are unknown.")
    shipped = dict(re.fullmatch(r"(.+?)-(\d+\..*)", path.name).groups() for path in libs)
    found = []
    for dep in sorted((app / "deps" / target).iterdir()):
        metadata = dep / "hex_metadata.config"
        if (libs and dep.name not in shipped) or not metadata.is_file():
            continue
        text = re.sub(r"\s", "", metadata.read_text())
        licences = re.search(r'\{<<"licenses">>,\[(.*?)\]\}', text)
        found.append((dep.name, shipped.get(dep.name, ""),
                      re.findall(r'<<"(.*?)">>', licences[1]) if licences else [], dep))
    return found, shipped.get("elixir")


def stage(target, work, inputs, root, licence, notices, held):
    """Lay the bundle out under ROOT and return what the notice lists."""
    system_name, triple, driver = SYSTEMS[target]
    system = work / system_name
    if (system / "rail-profile").read_text() != "release" or (system / "rootfs_overlay/rail-setup").exists():
        raise ValueError("only a clean release build can be bundled")
    found = sorted(system.glob(".nerves/artifacts/*/legal-info"))
    if len(found) != 1:
        raise ValueError("run legal-info in the build's one artifact directory first")
    legal = found[0]
    (root / "buildroot").mkdir()
    for name in ("manifest.csv", "host-manifest.csv"):
        shutil.copyfile(legal / name, root / "buildroot" / name)
    # The saved configuration names the build machine's directories.
    config = (legal / "buildroot.config").read_text().replace(str(system), "SYSTEM")
    # Buildroot repeats the external tree's directory in a comment.
    external = re.search(r'(?m)^BR2_EXTERNAL_NERVES_PATH="(.+)"$', config)
    if external:
        config = config.replace(external[1], "NERVES_SYSTEM_BR")
    (root / "buildroot/buildroot.config").write_text(config)
    for name in BUILDROOT:
        shutil.copyfile(pinned(inputs, name), root / "buildroot" / name)
    copy_tree(legal / "licenses", root / "licenses")
    replaced = False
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
            replaced = True
        else:
            copy_tree(package, dest)
    if not replaced or not (root / "toolchain").is_dir():
        raise ValueError("legal-info lacks the radio driver or the toolchain")
    copy_tree(system, root / "system", skip=(".nerves", "_build", "deps", "build.log"))
    if (work / "overlay").is_dir():
        # FRAME156's reviewed baseline, which the firmware checks at boot.
        copy_tree(work / "overlay", root / "overlay")
    app = work / "picture_rail"
    # Compiled programs land beside the sources. They are not source.
    copy_tree(app, root / "application", skip=("_build", "deps"), programs=False)
    if licence:
        shutil.copyfile(licence, root / "application/LICENSE")
    packages, elixir = hex_packages(app, target, work, held)
    for name, _, licences, dep in packages:
        dest = root / "dependencies" / name
        # Licence texts sit at the top and beside assets a package embeds.
        for path in sorted(dep.rglob("*")):
            relative = path.relative_to(dep)
            named = (LICENSE_NAMES.match(path.name) or path.name.startswith("OFL")) and \
                path.suffix.lower() in ("", ".txt", ".md")
            if path.is_file() and not path.is_symlink() and (
                    named or any(LICENSE_NAMES.match(part) for part in relative.parts[:-1])):
                (dest / relative).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, dest / relative)
        if not dest.is_dir():
            # The package ships no licence text. Use the reviewed standard one.
            texts = [notices / "licenses" / (item + ".txt") for item in licences]
            if not texts or not all(text.is_file() for text in texts):
                held.append(f"No licence text for the package {name}.")
                continue
            dest.mkdir(parents=True)
            for text in texts:
                shutil.copyfile(text, dest / text.name)
    if (notices / "elixir").is_dir():
        copy_tree(notices / "elixir", root / "dependencies/elixir")
    else:
        held.append("No reviewed notices for Elixir (release/notices/elixir).")
    # The renderer is a precompiled library. Its notices are reviewed per version.
    version = re.search(r'"emerge": \{:hex, :emerge, "([^"]+)"', (app / "mix.lock").read_text())
    renderer = notices / f"emerge-{version[1] if version else 'unknown'}"
    if renderer.is_dir():
        copy_tree(renderer, root / "dependencies/emerge/native")
    else:
        held.append("No reviewed notices for this version of the Emerge renderer (release/notices).")
    with (legal / "manifest.csv").open(newline="") as rows:
        system_packages = [(row["PACKAGE"], row["VERSION"], row["LICENSE"]) for row in csv.DictReader(rows)]
    return system_packages, [(name, version, licences) for name, version, licences, _ in packages], elixir


def unpacked(name, data, depth=4):
    """A file's bytes, then everything packed inside it. A link or device gives None."""
    yield name, data
    if depth == 0:
        return
    for magic, opener in ((b"\x1f\x8b", gzip.decompress), (b"\xfd7zXZ\x00", lzma.decompress),
                          (b"BZh", bz2.decompress)):
        if data.startswith(magic):
            try:
                inner = opener(data)
            except (OSError, EOFError, lzma.LZMAError):
                return
            yield from unpacked(name + ":unpacked", inner, depth - 1)
            return
    if len(data) >= 512:
        # Any tar the library reads, including old ones without the ustar mark.
        try:
            with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
                for member in archive:
                    inner = f"{name}:{member.name}"
                    if member.isfile():
                        yield from unpacked(inner, archive.extractfile(member).read(), depth - 1)
                    elif not member.isdir():
                        yield inner, None
        except tarfile.TarError:
            return


def payload(name):
    """Whether a name looks like a device file, however it is packed or cased."""
    name = name.lower()
    while name.endswith(PACKED):
        name = name.rsplit(".", 1)[0]
    return name.endswith(PAYLOAD) and not Path(name).name.startswith("license")


def audit(root, work):
    """Refuse device payloads, owner files, local paths and the unfiltered inputs."""
    local = [str(work).encode(), str(Path.home()).encode()]
    for path in sorted(root.rglob("*")):
        name = path.relative_to(root).as_posix()
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ValueError(f"unexpected entry {name}")
        if any(item in "/" + name.lower() for item in PRIVATE):
            raise ValueError(f"private entry {name}")
        if not path.is_file():
            continue
        if payload(name) and name not in WEIGHTS:
            raise ValueError(f"binary payload {name}")
        if re.search(r"nerves_toolchain_[^/]*\.tar", name) or digest(path) in FORBIDDEN:
            raise ValueError(f"unfiltered input {name}")
        data = path.read_bytes()
        if data.startswith(ELF):
            raise ValueError(f"compiled program {name}")
        if name.startswith("buildroot/") and any(item in data for item in local):
            raise ValueError(f"build machine path in {name}")
        if not name.startswith(UPSTREAM) or name.endswith(tuple(DRIVERS)):
            for inner, content in unpacked(name, data):
                inner = inner[len(name):]
                if content is None:
                    raise ValueError(f"packed link or device {name}{inner}")
                if content.startswith(ELF):
                    raise ValueError(f"packed program {name}{inner}")
                if payload(inner) or any(item in inner.replace(":", "/").lower() + "/" for item in PRIVATE):
                    raise ValueError(f"packed payload {name}{inner}")


def scan_owner(root, blobs):
    """Local check that no complete owner payload is in the bundle, however packed."""
    if not blobs:
        return
    for path in sorted(root.rglob("*")):
        if path.is_file():
            for name, data in unpacked(path.relative_to(root).as_posix(), path.read_bytes()):
                if data is not None and any(blob in data for blob in blobs):
                    raise ValueError(f"owner payload in {name}")


def asset(target, work):
    """The release file's name without its version, as draft_release expects it."""
    if target == "pf1007l":
        return target
    baseline = work / "overlay/etc/rail/baseline.id"
    return "rk3326_frame156-" + (baseline.read_text().strip() if baseline.is_file() else "candidate")


def inventory(name, target, work, root, record):
    """Tie the release file to the exact sources and how to build them."""
    image = work / f"_build/{target}_prod/nerves/images/picture_rail.fw"
    commit, tree = record.get("system", ["unknown", "unknown"])
    lines = [f"{name}.fw SHA-256: " + (digest(image) if image.is_file() else "not built"), "",
             f"application/: Picture Rail at commit {record.get('picture_rail', 'unknown')}, with the",
             "  scripts that prepare the system and run the build.",
             f"system/: {SYSTEMS[target][0]} at commit {commit} (tree {tree}),",
             f"  with Picture Rail's scripts/systems/{target}.patch and build profile applied.",
             "buildroot/: Buildroot, the Nerves patches and tree it is built with, the",
             "  configuration and the package lists.",
             "sources/: every package's source and patches, as Buildroot fetched them. The",
             "  radio driver archive holds only the driver sources.",
             f"toolchain/: Nerves toolchain {CONFIG['toolchain']}: its recipe, crosstool-NG, the glibc",
             "  and GCC sources, and the configuration it was built with.", "",
             "To build: put the files under sources/ in the Nerves download directory",
             "(~/.nerves/dl). The radio driver there holds only its sources, so point",
             f"{SYSTEMS[target][2].upper()}_OVERRIDE_SRCDIR at it, unpacked with its patches applied. Then, in",
             "application/, run mix deps.get --check-locked and then mix firmware, both with",
             f"MIX_TARGET={target}, MIX_ENV=prod,",
             f"RAIL_PROFILE=release and {target.upper()}_SYSTEM_PATH set to ../system. With an overlay/",
             "directory, also set RAIL_VERIFIED_OVERLAY to ../overlay and RAIL_BASELINE to the",
             "contents of overlay/etc/rail/baseline.id. Mix fetches",
             "nerves_system_br, which unpacks and patches Buildroot; both are in buildroot/.",
             "application/scripts/ota-build is what prepared system/ from the commit above.", "",
             "SHA-256 of every file here:"]
    for path in sorted(root.rglob("*")):
        if path.is_file():
            lines.append(f"{digest(path)}  {path.relative_to(root).as_posix()}")
    return "\n".join(lines) + "\n"


def notice(name, root, listed, held):
    def first(path):
        return path.read_text(errors="replace").strip() if path.is_file() else ""

    system_packages, packages, elixir = listed
    lines = [f"Picture Rail, {name}", "",
             f"The complete corresponding source for {name}.fw, with every licence text,",
             f"patch, configuration and build script, is {name}-source.tar.xz in this release.",
             "SOURCES.txt in that archive ties this file to its sources. The paths below",
             "are inside the archive.", ""]
    if held:
        lines += ["NOT CLEARED FOR DISTRIBUTION:"] + ["  - " + item for item in held] + [""]
    own = [line.strip() for line in first(root / "application/LICENSE").splitlines() if line.strip()]
    lines += ["Picture Rail itself (application/LICENSE): " +
              (", ".join(own[:2]) if own else "no licence granted"), "",
              "System packages (licenses/PACKAGE, sources/PACKAGE):"]
    lines += [f"  {package} {ver}: {licence}" for package, ver, licence in system_packages
              if package != "toolchain-external-custom"]
    lines += ["", "C library and compiler runtime (toolchain/): glibc 2.43, LGPL-2.1-or-later;",
              "  libgcc, libstdc++, libatomic, libgomp and libgfortran from GCC 15.3.0,",
              "  GPL-3.0-or-later with the GCC Runtime Library Exception.", "",
              "Erlang and Elixir packages (dependencies/NAME):",
              f"  elixir, eex, iex and logger {elixir or str()}: Apache-2.0, with Unicode data"]
    lines += [f"  {package} {ver}: {', '.join(licences) or 'see its files'}"
              for package, ver, licences in packages]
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
    try:
        with tarfile.open(plain, "w", format=tarfile.PAX_FORMAT) as archive:
            for path in sorted(root.rglob("*")):
                info = tarfile.TarInfo((Path(root.name) / path.relative_to(root)).as_posix())
                if path.is_dir():
                    info.type, info.mode = tarfile.DIRTYPE, 0o755
                    archive.addfile(info)
                else:
                    info.size = path.stat().st_size
                    info.mode = 0o755 if path.stat().st_mode & 0o100 else 0o644
                    with path.open("rb") as stream:
                        archive.addfile(info, stream)
        subprocess.run(["xz", "-T4", "-6", "-f", plain], check=True)
    finally:
        plain.unlink(missing_ok=True)


def update_notice(path, target, text):
    """One section per target in the release's single NOTICE.txt."""
    sections = dict(re.findall(r"==== (\S+) ====\n(.*?)(?=\n==== \S+ ====\n|\Z)",
                               path.read_text() if path.exists() else "", re.S))
    if text is None:
        sections.pop(target, None)
    else:
        # A line in a notice must never read as a section mark.
        sections[target] = re.sub(r"(?m)^====", " ====", text).rstrip("\n") + "\n"
    if sections:
        path.write_text("\n".join(f"==== {key} ====\n" + sections[key] for key in sorted(sections)))
    else:
        path.unlink(missing_ok=True)


def provenance(target, work, held):
    """What ota-build recorded when it made WORK, not what is checked out now."""
    path = work / "provenance.json"
    if not path.is_file():
        held.append("The build has no record of the commits it came from.")
        return {}
    record = json.loads(path.read_text())
    if record.get("target") != target or record.get("dirty", True):
        held.append("The build came from uncommitted changes or another target.")
    return record


def withdraw(target, version, work, output):
    """Whatever happens next, nothing cleared stays behind from an earlier run."""
    release = output / f"{asset(target, work)}-{version}-source.tar.xz"
    release.unlink(missing_ok=True)
    update_notice(output / "NOTICE.txt", target, None)
    return release


def build(target, version, work, inputs, output, licence, review=False, blobs=(),
          notices=HERE.parent / "release/notices"):
    if not re.fullmatch(r"(?:0|[1-9]\d*)(?:\.(?:0|[1-9]\d*)){2}", version):
        raise ValueError("stable SemVer required")
    name = f"{asset(target, work)}-{version}"
    held = list(CONFIG["holds"].get(target, [])) + list(CONFIG["holds"].get("all", []))
    record = provenance(target, work, held)
    if not (work / f"_build/{target}_prod/nerves/images/picture_rail.fw").is_file():
        held.append("The firmware file is missing from the build.")
    if name.startswith("rk3326_frame156-candidate"):
        held.append("This is a candidate build without a reviewed baseline.")
    if not licence:
        held.append("Picture Rail has no licence of its own, so nobody else may redistribute it.")
    release = withdraw(target, version, work, output)
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        root = Path(tmp) / (name + "-source")
        root.mkdir()
        listed = stage(target, work, inputs, root, licence, notices, held)
        audit(root, work)
        scan_owner(root, blobs)
        if held and not review:
            raise ValueError("held: " + " ".join(held))
        text = notice(name, root, listed, held)
        (root / "NOTICE.txt").write_text(text)
        (root / "SOURCES.txt").write_text(inventory(name, target, work, root, record))
        archive = output / (name + "-source.review.tar.xz") if held else release
        pack(root, archive)
    if not held:
        (output / (name + "-source.review.tar.xz")).unlink(missing_ok=True)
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
    args.output.mkdir(parents=True, exist_ok=True)
    withdraw(args.target, args.version, args.work.resolve(strict=True), args.output)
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
