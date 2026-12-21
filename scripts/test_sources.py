import gzip
import hashlib
import io
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import draft_release
import source_bundle


def old_tar(name, content):
    """A one-file tar in the oldest layout, which has no ustar mark."""
    header = bytearray(tar_bytes({name: content}, tarfile.USTAR_FORMAT)[:512])
    header[257:265] = bytes(8)
    header[148:156] = b" " * 8
    header[148:156] = b"%06o\0 " % sum(header)
    body = content + bytes(-len(content) % 512)
    return bytes(header) + body + bytes(1024)


def write(path, data=b"text\n"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def tar_bytes(files, layout=tarfile.PAX_FORMAT):
    data = io.BytesIO()
    with tarfile.open(fileobj=data, mode="w", format=layout) as archive:
        for name, content in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(content)
            archive.addfile(info, io.BytesIO(content))
    return data.getvalue()


def package(path, licence, files=("LICENSE",)):
    write(path / "hex_metadata.config",
          b'{<<"licenses">>,\n [<<"' + licence + b'">>]}.\n{<<"name">>,<<"x">>}.\n')
    for name in files:
        write(path / name, b"terms of " + path.name.encode() + b"\n")


class Bundle(unittest.TestCase):
    target, system_name, triple, driver = "pf1007l", "nerves_system_pf1007l", "armv7_nerves_linux_gnueabihf", "aic8800"

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.work, self.inputs, self.out = (self.tmp / name for name in ("work", "inputs", "out"))
        self.out.mkdir()
        self.licence = write(self.tmp / "LICENSE", b"\n   Apache License\n   Version 2.0\n\nterms\n")
        self.system = system = self.work / self.system_name
        write(system / "rail-profile", b"release")
        write(system / "nerves_defconfig")
        write(system / ".nerves/artifacts/x/images/zImage", b"built")
        legal = system / ".nerves/artifacts/x/legal-info"
        write(legal / "manifest.csv", b'"PACKAGE","VERSION","LICENSE"\n"linux","6","GPL-2.0"\n')
        write(legal / "host-manifest.csv")
        write(legal / "buildroot.config", f'BR2_DEFCONFIG="{system}/nerves_defconfig"\n'
              f'BR2_EXTERNAL_NERVES_PATH="{Path.home()}/deps/nerves_system_br"\n'
              f'# Nerves br2-external tree (in {Path.home()}/deps/nerves_system_br)\n'.encode())
        write(legal / "licenses/linux-6/COPYING")
        write(legal / "licenses/gcc/LICENSE.IMG")
        write(legal / "sources/linux-6/linux-6.tar.xz", b"kernel")
        self.mixed = write(legal / f"sources/{self.driver}-1/{self.driver}-1.tar.gz", b"driver and firmware")
        write(legal / f"sources/{self.driver}-1/0001-fix.patch")
        write(legal / f"sources/{self.driver}-1/series", b"0001-fix.patch\n")
        binary = write(legal / f"sources/toolchain-external-custom/nerves_toolchain_{self.triple}-x.tar.xz",
                       tar_bytes({"t/nerves-toolchain.tag": b"15.3.0\n", "t/ct-ng.config": b"c",
                                  "t/bin/gcc": b"\x7fELF", "t/share/licenses/../../escape": b"x",
                                  "t/share/licenses/glibc/COPYING.LIB": b"LGPL"}))
        app = self.work / "picture_rail"
        write(app / "mix.exs")
        write(app / "mix.lock", b'%{\n  "emerge": {:hex, :emerge, "0.5.1", "aa", [:mix]},\n}\n')
        write(app / "priv/yunet/weights.bin", b"\0weights")
        write(app / "priv/faces", b"\x7fELF compiled")
        deps = app / "deps" / self.target
        package(deps / "jason", b"Apache-2.0")
        package(deps / "credo", b"MIT")
        package(deps / "castore", b"Apache-2.0", files=())
        package(deps / "emerge", b"Apache-2.0", files=("LICENSE", "NOTICE"))
        rel = self.work / f"_build/{self.target}_prod/rel/picture_rail/lib"
        for name in ("jason-1.4.5", "castore-1.0.22", "emerge-0.5.1", "elixir-1.20.4", "stdlib-8.1"):
            write(rel / name / "ebin/x.app")
        self.image = write(self.work / f"_build/{self.target}_prod/nerves/images/picture_rail.fw", b"firmware")
        write(app / "scripts/ota-build", b"#!/usr/bin/env python3\n")
        write(deps / "emerge/native/fonts/inter/OFL.txt", b"font terms\n")
        write(deps / "emerge/native/fonts/inter/Inter.ttf", b"font")
        write(deps / "emerge/lib/license_check.ex", b"code")
        self.record = write(self.work / "provenance.json", source_bundle.json.dumps(dict(
            target=self.target, picture_rail="abc123", system=["def456", "789abc"], dirty=False)).encode())
        self.notices = self.tmp / "notices"
        write(self.notices / "emerge-0.5.1/crates.json", b"[]")
        write(self.notices / "elixir/LICENSE")
        write(self.notices / "licenses/Apache-2.0.txt", b"standard text\n")
        pins = {}
        for name in source_bundle.PINS:
            data = name.encode()
            write(self.inputs / name, data)
            pins[name] = {"sha256": hashlib.sha256(data).hexdigest()}
        config = dict(source_bundle.CONFIG, holds={},
                      toolchains={self.triple: hashlib.sha256(binary.read_bytes()).hexdigest()})
        for target, value in (("PINS", pins), ("CONFIG", config),
                              ("FORBIDDEN", {hashlib.sha256(self.mixed.read_bytes()).hexdigest()})):
            patcher = patch.object(source_bundle, target, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def build(self, **options):
        options.setdefault("licence", self.licence)
        options.setdefault("notices", self.notices)
        return source_bundle.build(self.target, "0.2.0", self.work, self.inputs, self.out, **options)

    def read(self, archive):
        with tarfile.open(archive) as bundle:
            return {member.name.split("/", 1)[-1]: bundle.extractfile(member).read()
                    for member in bundle if member.isfile()}

    def refused(self, pattern, **options):
        with self.assertRaisesRegex(ValueError, pattern):
            self.build(**options)


class Clean(Bundle):
    def test_contents(self):
        archive, held = self.build()
        self.assertEqual((archive.name, held), ("pf1007l-0.2.0-source.tar.xz", []))
        draft_release.check_sources(archive)
        files = self.read(archive)
        for name in ("sources/aic8800-1/aic8800.tar", "sources/aic8800-1/0001-fix.patch",
                     "sources/aic8800-1/series", "sources/linux-6/linux-6.tar.xz",
                     "licenses/linux-6/COPYING", "licenses/gcc/LICENSE.IMG",
                     "toolchain/share/licenses/glibc/COPYING.LIB", "toolchain/ct-ng.config",
                     "toolchain/glibc-2.43.tar.xz", "toolchain/gcc-15.3.0.tar.xz",
                     "buildroot/buildroot-2026.08.tar.gz", "buildroot/nerves_system_br-1.35.2.tar",
                     "system/nerves_defconfig", "application/priv/yunet/weights.bin",
                     "dependencies/jason/LICENSE", "dependencies/emerge/NOTICE",
                     "dependencies/castore/Apache-2.0.txt", "dependencies/elixir/LICENSE",
                     "dependencies/emerge/native/crates.json", "NOTICE.txt", "SOURCES.txt",
                     "dependencies/emerge/native/fonts/inter/OFL.txt", "application/scripts/ota-build"):
            self.assertIn(name, files)
        self.assertEqual(files["application/LICENSE"], self.licence.read_bytes())
        self.assertEqual(files["sources/aic8800-1/aic8800.tar"], b"aic8800.tar")
        for name in files:
            self.assertFalse(name.startswith(("system/.nerves", "dependencies/credo", "toolchain/bin"))
                             or name.endswith(("aic8800-1.tar.gz", "escape", "priv/faces")), name)
        self.assertNotIn("dependencies/emerge/native/fonts/inter/Inter.ttf", files)
        self.assertNotIn("dependencies/emerge/lib/license_check.ex", files)
        self.assertFalse((self.tmp / "escape").exists() or (self.out / "escape").exists())
        self.assertEqual(files["buildroot/buildroot.config"],
                         b'BR2_DEFCONFIG="SYSTEM/nerves_defconfig"\nBR2_EXTERNAL_NERVES_PATH="NERVES_SYSTEM_BR"\n'
                         b'# Nerves br2-external tree (in NERVES_SYSTEM_BR)\n')
        notice = files["NOTICE.txt"].decode()
        for line in ("Picture Rail itself (application/LICENSE): Apache License, Version 2.0",
                     "  linux 6: GPL-2.0", "  castore 1.0.22: Apache-2.0", "  jason 1.4.5: Apache-2.0",
                     "  elixir, eex, iex and logger 1.20.4: Apache-2.0, with Unicode data",
                     "terms of emerge"):
            self.assertIn(line, notice)
        self.assertNotIn("credo", notice)
        self.assertNotIn("NOT CLEARED", notice)
        sources = files["SOURCES.txt"].decode()
        self.assertIn("pf1007l-0.2.0.fw SHA-256: " + hashlib.sha256(b"firmware").hexdigest(), sources)
        self.assertIn("commit abc123", sources)
        self.assertIn("nerves_system_pf1007l at commit def456 (tree 789abc)", sources)
        self.assertIn(hashlib.sha256(b"kernel").hexdigest() + "  sources/linux-6/linux-6.tar.xz", sources)
        self.assertIn("  application/scripts/ota-build\n", sources)
        self.assertIn("  system/nerves_defconfig\n", sources)
        self.assertIn("PF1007L_SYSTEM_PATH set to ../system", sources)
        self.assertIn("mix deps.get --check-locked and then mix firmware", sources)
        self.assertEqual((self.out / "NOTICE.txt").read_text(), "==== pf1007l ====\n" + notice.rstrip("\n") + "\n")
        self.assertEqual({path.name for path in self.out.iterdir()}, {archive.name, "NOTICE.txt"})

    def test_reproducible_from_another_directory(self):
        first = self.build()[0].read_bytes()
        moved = self.tmp / "elsewhere"
        self.work.rename(moved)
        config = moved / self.system_name / ".nerves/artifacts/x/legal-info/buildroot.config"
        config.write_bytes(config.read_bytes().replace(str(self.work).encode(), str(moved).encode()))
        self.work = moved
        self.assertEqual(self.build()[0].read_bytes(), first)

    def test_notice_keeps_one_section_per_target(self):
        path = self.out / "NOTICE.txt"
        source_bundle.update_notice(path, "pf1007l", "one\n==== fake ====\nstill one\n\n")
        source_bundle.update_notice(path, "frame156", "two\n")
        before = path.read_text()
        source_bundle.update_notice(path, "pf1007l", "one\n==== fake ====\nstill one\n\n")
        self.assertEqual(path.read_text(), before)
        self.assertEqual(before, "==== frame156 ====\ntwo\n\n==== pf1007l ====\none\n ==== fake ====\nstill one\n")
        source_bundle.update_notice(path, "frame156", None)
        self.assertEqual(path.read_text(), "==== pf1007l ====\none\n ==== fake ====\nstill one\n")
        source_bundle.update_notice(path, "pf1007l", None)
        self.assertFalse(path.exists())


class Held(Bundle):
    def test_a_hold_withdraws_what_was_cleared(self):
        release, _ = self.build()
        self.refused("no licence of its own", licence=None)
        self.assertEqual(list(self.out.iterdir()), [])
        self.build()
        write(self.system / "board/stock.dtb")
        self.refused("binary payload")
        self.assertEqual(list(self.out.iterdir()), [])
        (self.system / "board/stock.dtb").unlink()
        self.build(licence=None, review=True)
        release, _ = self.build()
        self.assertEqual({path.name for path in self.out.iterdir()}, {release.name, "NOTICE.txt"})
        archive, held = self.build(licence=None, review=True)
        self.assertEqual(archive.name, "pf1007l-0.2.0-source.review.tar.xz")
        self.assertEqual(len(held), 1)
        self.assertEqual([path.name for path in self.out.iterdir()], [archive.name])
        self.assertIn(b"NOT CLEARED FOR DISTRIBUTION:\n  - Picture Rail has no licence",
                      self.read(archive)["NOTICE.txt"])
        with self.assertRaises(ValueError):
            draft_release.verify(self.out, dict(version="0.2.0"))

    def test_each_hold(self):
        for name, value in (("all", ["sign-off"]), ("pf1007l", ["open question"])):
            with patch.dict(source_bundle.CONFIG, holds={name: value}):
                self.refused(value[0])
        with patch.dict(source_bundle.CONFIG, holds={"frame156": ["other target"]}):
            self.build()
        for change in (dict(dirty=True), dict(target="frame156")):
            good = self.record.read_bytes()
            self.record.write_text(source_bundle.json.dumps(dict(source_bundle.json.loads(good), **change)))
            self.refused("uncommitted changes or another target")
            self.record.write_bytes(good)
        self.record.unlink()
        self.refused("no record of the commits")
        write(self.record, good)
        self.image.unlink()
        self.refused("firmware file is missing")
        write(self.image, b"firmware")
        (self.notices / "emerge-0.5.1").rename(self.notices / "emerge-0.5.0")
        self.refused("Emerge renderer")
        (self.notices / "emerge-0.5.0").rename(self.notices / "emerge-0.5.1")
        (self.notices / "licenses/Apache-2.0.txt").unlink()
        self.refused("No licence text for the package castore")
        write(self.notices / "licenses/Apache-2.0.txt")
        (self.notices / "elixir/LICENSE").unlink()
        (self.notices / "elixir").rmdir()
        self.refused("Elixir")
        write(self.notices / "elixir/LICENSE")
        shutil_rel = self.work / f"_build/{self.target}_prod/rel"
        shutil_rel.rename(self.tmp / "rel")
        self.refused("not built")
        (self.tmp / "rel").rename(shutil_rel)
        self.build()

    def test_real_holds_block_only_the_unqualified_target(self):
        holds = source_bundle.json.loads((source_bundle.HERE / "source-pins.json").read_text())["holds"]
        self.assertEqual(list(holds), ["pf1007l"])
        with patch.dict(source_bundle.CONFIG, holds=holds):
            self.refused("signed off")


    def test_command_withdraws_before_its_own_checks(self):
        release, _ = self.build()
        argv = ["source_bundle.py", self.target, "0.2.0", str(self.work), "--inputs", str(self.inputs),
                "--output", str(self.out), "--owner", "pf1007l/none", str(self.tmp / "missing")]
        with patch.object(source_bundle.sys, "argv", argv), self.assertRaises(Exception):
            source_bundle.main()
        self.assertEqual(list(self.out.iterdir()), [])


class Refused(Bundle):
    def test_payloads_links_and_owner_files(self):
        system, app = self.system, self.work / "picture_rail"
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w") as archive:
            link = tarfile.TarInfo("docs/readme")
            link.type, link.linkname = tarfile.SYMTYPE, "/etc/passwd"
            archive.addfile(link)
        linked = data.getvalue()
        cases = {
            system / "rootfs_overlay/lib/firmware/x.fw": b"x",
            system / "board/STOCK.DTB": b"x",
            system / "board/wifi.ko.xz": b"x",
            system / "board/boot.IMG.gz": b"x",
            system / "board/rk-kernel.dtb": b"x",
            system / "copy.tar.gz": self.mixed.read_bytes(),
            system / "tool": b"\x7fELF program",
            system / "bundle.tar": tar_bytes({"a/stock.dtb": b"x"}),
            system / "bundle.tgz": gzip.compress(tar_bytes({"a/b.tar": tar_bytes({"c/touch.fw": b"x"})})),
            system / "keys.tar": tar_bytes({"home/.ssh/config": b"x"}),
            system / "tools.tar": tar_bytes({"bin/helper": b"\x7fELF program"}),
            system / "twice.tar.xz.gz": gzip.compress(source_bundle.lzma.compress(
                tar_bytes({"bin/helper": b"\x7fELF program"}))),
            system / "linked.tar": linked,
            system / "old.tar": old_tar("a/touch.fw.gz", b"x"),
            system / "old-program.tar": old_tar("a/helper", b"\x7fELF"),
            system / "root-ssh.tar": tar_bytes({".ssh/config": b"x"}),
            system / "root-owner.tar": tar_bytes({"owner/private.txt": b"x"}),
            system / "root-backups.tar": tar_bytes({"backups/data.txt": b"x"}),
            app / "priv/id_ed25519": b"x",
            app / "priv/other/weights.bin": b"x",
            system / "rootfs_overlay/rail-setup/token": b"x",
        }
        for path, data in cases.items():
            write(path, data)
            with self.subTest(path=path.name), self.assertRaises(ValueError):
                self.build()
            path.unlink()
        (system / "rootfs_overlay/rail-setup").rmdir()
        self.build()
        (system / "link").symlink_to("nerves_defconfig")
        self.refused("link")
        (system / "link").unlink()
        write(system / "rail-profile", b"private")
        self.refused("clean release")

    def test_unreviewed_inputs(self):
        legal = self.system / ".nerves/artifacts/x/legal-info"
        write(self.inputs / "glibc-2.43.tar.xz", b"other")
        self.refused("unreviewed input glibc")
        write(self.inputs / "glibc-2.43.tar.xz", b"glibc-2.43.tar.xz")
        (self.inputs / "aic8800.tar").unlink()
        self.refused("unreviewed input aic8800")
        write(self.inputs / "aic8800.tar", b"aic8800.tar")
        with patch.dict(source_bundle.CONFIG, toolchains={self.triple: "0" * 64}):
            self.refused("unreviewed toolchain")
        with patch.dict(source_bundle.CONFIG, toolchains={}):
            self.refused("unreviewed toolchain")
        config = legal / "buildroot.config"
        config.write_bytes(config.read_bytes() + f'BR2_DL_DIR="{Path.home()}/dl"\n'.encode())
        self.refused("build machine path")
        config.write_bytes(b"")
        driver = legal / "sources/aic8800-1"
        driver.rename(legal / "sources/other-1")
        self.refused("lacks the radio driver")
        (legal / "sources/other-1").rename(driver)
        write(self.system / ".nerves/artifacts/y/legal-info/manifest.csv")
        self.refused("legal-info")
        for version in ("0.2", "0.2.0-rc.1", "v0.2.0"):
            with self.assertRaisesRegex(ValueError, "SemVer"):
                source_bundle.build(self.target, version, self.work, self.inputs, self.out, self.licence)

    def test_owner_scan_reads_packed_files(self):
        blob = b"stock touch firmware " * 8
        hidden = gzip.compress(tar_bytes({"a/inner.tar.gz": gzip.compress(tar_bytes({"b/c": b"pad" + blob}))}))
        twice = gzip.compress(source_bundle.lzma.compress(tar_bytes({"b/c": blob})))
        for name, data in (("plain", b"pad" + blob + b"pad"), ("one.gz", gzip.compress(blob)),
                           ("deep.tgz", hidden), ("twice.tar.xz.gz", twice),
                           ("old.tar", old_tar("a/touch.gz", gzip.compress(blob)))):
            path = write(self.system / "package" / name, data)
            self.refused("owner payload", blobs={blob})
            self.build(blobs={b"something else entirely"})
            path.unlink()
        self.build(blobs={blob})


class Frame(Bundle):
    target, system_name, triple, driver = "frame156", "nerves_system_rk3326_frame156", "aarch64_nerves_linux_gnu", "rk915"

    def test_names_follow_the_baseline(self):
        archive, held = self.build(review=True)
        self.assertEqual(archive.name, "rk3326_frame156-candidate-0.2.0-source.review.tar.xz")
        self.assertEqual(held, ["This is a candidate build without a reviewed baseline."])
        self.refused("candidate")
        archive.unlink()
        write(self.work / "overlay/etc/rail/baseline.id", b"a" * 64 + b"\n")
        archive, held = self.build()
        self.assertEqual((archive.name, held), (f"rk3326_frame156-{'a' * 64}-0.2.0-source.tar.xz", []))
        self.assertEqual({path.name for path in self.out.iterdir()}, {archive.name, "NOTICE.txt"})
        files = self.read(archive)
        self.assertIn("sources/rk915-1/rk915.tar", files)
        self.assertIn(f"rk3326_frame156-{'a' * 64}-0.2.0.fw SHA-256", files["SOURCES.txt"].decode())
        self.assertIn("nerves_system_rk3326_frame156 at commit def456", files["SOURCES.txt"].decode())
        self.assertIn("RK915_OVERRIDE_SRCDIR", files["SOURCES.txt"].decode())
        self.assertEqual(files["overlay/etc/rail/baseline.id"], b"a" * 64 + b"\n")
        self.assertIn("RAIL_VERIFIED_OVERLAY to ../overlay", files["SOURCES.txt"].decode())


class Gather(Bundle):
    def test_fills_and_verifies(self):
        for path in self.inputs.iterdir():
            path.unlink()
        cache = self.tmp / "dl"

        def prepare(downloads, destination):
            destination.mkdir()
            for name in source_bundle.DRIVERS:
                write(destination / name, name.encode())

        served = {}

        class Response(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *_):
                return False

        def urlopen(request, timeout):
            served[request.full_url] = timeout
            return Response(request.full_url.rsplit("/", 1)[1].encode())

        pins = {name: dict(pin, url="https://example.invalid/" + name)
                for name, pin in source_bundle.PINS.items() if name not in source_bundle.DRIVERS}
        pins.update({name: source_bundle.PINS[name] for name in source_bundle.DRIVERS})
        write(cache / "buildroot-2026.08.tar.gz", b"buildroot-2026.08.tar.gz")
        with patch.object(source_bundle, "PINS", pins), patch.dict("os.environ", NERVES_DL_DIR=str(cache), HEX_HOME=str(self.tmp / "hex")), \
                patch.object(source_bundle.driver_sources, "prepare", prepare), \
                patch.object(source_bundle.urllib.request, "urlopen", urlopen):
            source_bundle.gather(self.inputs)
            self.assertEqual({path.name for path in self.inputs.iterdir()}, set(pins))
            self.assertNotIn("https://example.invalid/buildroot-2026.08.tar.gz", served)
            self.assertTrue(served and all(served.values()))
            self.build()
            (self.inputs / "aic8800.tar").unlink()
            source_bundle.gather(self.inputs)
            self.assertTrue((self.inputs / "aic8800.tar").is_file())
            (self.inputs / "glibc-2.43.tar.xz").unlink()
            pins["glibc-2.43.tar.xz"] = dict(pins["glibc-2.43.tar.xz"], sha256="0" * 64)
            with self.assertRaisesRegex(ValueError, "unreviewed input glibc"):
                source_bundle.gather(self.inputs)
            self.assertEqual([path.name for path in self.inputs.iterdir() if "glibc" in path.name], [])
            del pins["glibc-2.43.tar.xz"]["url"]
            with self.assertRaisesRegex(ValueError, "no source for input glibc"):
                source_bundle.gather(self.inputs)


del Bundle

if __name__ == "__main__":
    unittest.main()
