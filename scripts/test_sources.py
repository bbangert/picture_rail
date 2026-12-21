import hashlib
import io
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import source_bundle


def write(path, data=b"text\n"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def tar(path, files):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(path, "w") as archive:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
    return path


class Bundle(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.work, self.inputs, self.out = (self.tmp / name for name in ("work", "inputs", "out"))
        self.out.mkdir()
        self.licence = write(self.tmp / "LICENSE", b"Apache License 2.0\n")
        system = self.work / "nerves_system_pf1007l"
        write(system / "rail-profile", b"release")
        write(system / "nerves_defconfig")
        write(system / ".nerves/artifacts/x/images/zImage", b"built")
        legal = system / ".nerves/artifacts/x/legal-info"
        write(legal / "manifest.csv", b'"PACKAGE","VERSION","LICENSE"\n"linux","6","GPL-2.0"\n')
        write(legal / "host-manifest.csv")
        write(legal / "buildroot.config")
        write(legal / "licenses/linux-6/COPYING")
        write(legal / "sources/linux-6/linux-6.tar.xz", b"kernel")
        self.mixed = write(legal / "sources/aic8800-1/aic8800-1.tar.gz", b"driver and firmware")
        write(legal / "sources/aic8800-1/0001-fix.patch")
        write(legal / "sources/aic8800-1/series", b"0001-fix.patch\n")
        tar(legal / "sources/toolchain-external-custom/nerves_toolchain_armv7_nerves_linux_gnueabihf-x.tar.xz",
            {"t/nerves-toolchain.tag": b"15.3.0\n", "t/ct-ng.config": b"c", "t/bin/gcc": b"\x7fELF",
             "t/share/licenses/glibc/COPYING.LIB": b"LGPL"})
        app = self.work / "picture_rail"
        write(app / "mix.exs")
        write(app / "priv/yunet/weights.bin", b"\0weights")
        write(app / "deps/pf1007l/jason/LICENSE")
        write(app / "deps/pf1007l/credo/LICENSE")
        write(app / "deps/pf1007l/emerge/NOTICE", b"Emerge notice\n")
        write(self.work / "_build/pf1007l_prod/rel/picture_rail/lib/jason-1.4.5/ebin/jason.app")
        write(self.work / "_build/pf1007l_prod/rel/picture_rail/lib/emerge-0.5.1/ebin/emerge.app")
        write(app / "mix.lock", b'%{\n  "emerge": {:hex, :emerge, "0.5.1", "aa", [:mix]},\n}\n')
        self.notices = self.tmp / "notices"
        write(self.notices / "emerge-0.5.1/crates.json", b"[]")
        pins = {}
        for name in source_bundle.PINS:
            data = name.encode()
            write(self.inputs / name, data)
            pins[name] = {"sha256": hashlib.sha256(data).hexdigest()}
        for target, value in (("PINS", pins), ("CONFIG", dict(source_bundle.CONFIG, holds={})),
                              ("FORBIDDEN", {hashlib.sha256(self.mixed.read_bytes()).hexdigest()})):
            patcher = patch.object(source_bundle, target, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def build(self, **options):
        options.setdefault("licence", self.licence)
        options.setdefault("notices", self.notices)
        return source_bundle.build("pf1007l", "0.2.0", self.work, self.inputs, self.out, **options)

    def names(self, archive):
        with tarfile.open(archive) as bundle:
            return {member.name.split("/", 1)[-1] for member in bundle}

    def test_clean_bundle(self):
        archive, held = self.build()
        self.assertEqual((archive.name, held), ("pf1007l-0.2.0-source.tar.xz", []))
        names = self.names(archive)
        for name in ("sources/aic8800-1/aic8800.tar", "sources/aic8800-1/0001-fix.patch",
                     "sources/linux-6/linux-6.tar.xz", "licenses/linux-6/COPYING",
                     "toolchain/share/licenses/glibc/COPYING.LIB", "toolchain/glibc-2.43.tar.xz",
                     "buildroot/buildroot-2026.08.tar.gz", "system/nerves_defconfig",
                     "application/LICENSE", "dependencies/jason/LICENSE", "NOTICE.txt",
                     "dependencies/emerge/native/crates.json"):
            self.assertIn(name, names)
        for name in ("sources/aic8800-1/aic8800-1.tar.gz", "toolchain/bin/gcc",
                     "dependencies/credo/LICENSE", "system/.nerves"):
            self.assertNotIn(name, names)
        text = (self.out / "NOTICE.txt").read_text()
        self.assertIn("==== pf1007l ====", text)
        self.assertIn("linux 6: GPL-2.0", text)
        self.assertNotIn("NOT CLEARED", text)
        first = archive.read_bytes()
        self.assertEqual(self.build()[0].read_bytes(), first)

    def test_holds_block_a_release_bundle(self):
        with self.assertRaisesRegex(ValueError, "no licence of its own"):
            self.build(licence=None)
        archive, held = self.build(licence=None, review=True)
        self.assertEqual(archive.name, "pf1007l-0.2.0-source.review.tar.xz")
        self.assertEqual(len(held), 1)
        self.assertFalse((self.out / "NOTICE.txt").exists())
        (self.notices / "emerge-0.5.1").rename(self.notices / "emerge-0.5.0")
        with self.assertRaisesRegex(ValueError, "Emerge renderer"):
            self.build()
        (self.notices / "emerge-0.5.0").rename(self.notices / "emerge-0.5.1")
        with patch.dict(source_bundle.CONFIG, holds={"pf1007l": ["open question"]}):
            with self.assertRaisesRegex(ValueError, "open question"):
                self.build()

    def test_refuses_payloads_and_private_builds(self):
        system = self.work / "nerves_system_pf1007l"
        for path, data in ((system / "rootfs_overlay/lib/firmware/x.fw", b"x"),
                           (system / "board/rk-kernel.dtb", b"x"),
                           (system / "copy.tar.gz", self.mixed.read_bytes()),
                           (self.work / "picture_rail/priv/id_ed25519", b"x")):
            write(path, data)
            with self.assertRaises(ValueError, msg=path):
                self.build()
            path.unlink()
        (system / "link").symlink_to("nerves_defconfig")
        with self.assertRaises(ValueError):
            self.build()
        (system / "link").unlink()
        write(self.inputs / "glibc-2.43.tar.xz", b"other")
        with self.assertRaisesRegex(ValueError, "unreviewed input"):
            self.build()
        write(self.inputs / "glibc-2.43.tar.xz", b"glibc-2.43.tar.xz")
        write(system / "rail-profile", b"private")
        with self.assertRaisesRegex(ValueError, "clean release"):
            self.build()

    def test_owner_scan_reads_nested_archives(self):
        blob = b"stock touch firmware " * 8
        tar(self.work / "nerves_system_pf1007l/package/vendor.tar", {"a/b": b"pad" + blob + b"pad"})
        with self.assertRaisesRegex(ValueError, "owner payload"):
            self.build(blobs={blob})
        self.build(blobs={b"something else entirely"})


if __name__ == "__main__":
    unittest.main()
