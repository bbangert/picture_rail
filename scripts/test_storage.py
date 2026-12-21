"""Exercise the actual preinit in an isolated directory with fake disk operations."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class StorageTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        script = Path(__file__).with_name("rail-storage").read_text()
        for name in ("sys", "proc", "dev", "rail-setup", "run", "etc"):
            script = script.replace("/" + name + "/", str(self.base / name) + "/")
        script = script.replace(" /rail-setup ", " " + str(self.base / "rail-setup") + " ")
        script = script.replace(" /root", " " + str(self.base / "root"))
        self.put("init", script)
        self.put("proc/device-tree/compatible", "pastigio,frame156-rk805")
        self.put("proc/self/mountinfo", "1 2 179:7 / / ro,relatime - squashfs /dev/root ro\n")
        self.put("sys/block/mmcblk0/device/type", "MMC")
        self.put("sys/block/mmcblk0/size", "61071360")
        for i, (start, size) in enumerate([(77824, 131072), (208896, 131072),
                                           (339968, 1048576), (1388544, 1048576),
                                           (2437120, 58634207)], 5):
            for key, val in dict(start=start, size=size, dev=f"179:{i}").items():
                self.put(f"sys/class/block/mmcblk0p{i}/{key}", str(val))
        self.put("rail-setup/board", "rk805")
        self.put("rail-setup/token", "a" * 64)
        self.put("rail-setup/SHA256SUMS", hashlib.sha256(b"rk805").hexdigest() + "  board\n")
        self.put("rail_setup", "a" * 64)
        self.put("picture_rail_baseline", "baseline")
        self.put("etc/rail/baseline.id", "baseline")
        self.put("etc/rail/boot.sha256", "".join(
            f"1 {hashlib.sha256(s.encode()).hexdigest()}\n" for s in ("a", "b")))
        self.put("dev/mmcblk0p5", "a")
        self.put("dev/mmcblk0p6", "b")
        self.put("nerves_fw_active", "a")
        self.put("nerves_fw_validated", "1")
        self.put("dev/kmsg", "")
        (self.base / "dev/mmcblk0p9").write_bytes(b"\xff"*131072)
        self.put("bin/fw_printenv", '#!/bin/sh\ncat "$2"')
        self.put("bin/fw_setenv", '#!/bin/sh\necho "$2" > "$1"')
        for name in ["sync", "mkfs.ext4", "mkfs.f2fs", "mount"]:
            self.put("bin/" + name, f"#!/bin/sh\necho {name} >> events\n" +
                     ("exit 1" if name.startswith("mkfs") else "exit 0"))
        for path in (self.base / "bin").iterdir():
            path.chmod(0o700)

    def put(self, name, data):
        path = self.base / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(data)

    def boot(self):
        result = subprocess.run(["sh", "init"], cwd=self.base, capture_output=True,
                                env=dict(os.environ, PATH=f"{self.base}/bin:/usr/bin:/bin"))
        self.assertNotEqual(result.returncode, 0)

    def test_failure_goes_to_the_kernel_log_and_never_the_console(self):
        self.put("proc/device-tree/compatible", "unknown")
        self.boot()
        self.assertIn("unknown board", (self.base / "dev/kmsg").read_text())
        for name in ("rail-storage", "rail-firmware"):
            self.assertNotIn(">/dev/console", Path(__file__).with_name(name).read_text())

    def test_interrupted_format_never_repeats(self):
        self.boot()
        self.assertEqual((self.base / "rail_setup").read_text().strip(), "consumed")
        self.boot()
        self.assertEqual((self.base / "events").read_text(), "sync\nmkfs.ext4\n")

    def test_torn_setup_marker_and_failed_readback(self):
        self.put("bin/fw_setenv", '#!/bin/sh\necho cons > "$1"')
        self.boot()
        self.boot()
        self.assertEqual((self.base / "events").read_text(), "sync\n")
        self.assertFalse((self.base / "run/rail-seed").exists())

    def test_read_only_storage_after_setup(self):
        self.put("rail_setup", "consumed")
        with (self.base / "proc/self/mountinfo").open("a") as mounts:
            mounts.write(f"2 1 179:9 / {self.base}/root ro,relatime - ext4 /dev/mmcblk0p9 ro\n")
        self.boot()
        self.assertFalse((self.base / "events").exists())
        self.assertFalse((self.base / "run/rail-board").exists())

    def test_contradictory_state(self):
        for name in ["rail_setup", "dev/mmcblk0p6", "rail-setup/board", "sys/class/block/mmcblk0p9/start",
                     "nerves_fw_active", "rail-setup/SHA256SUMS"]:
            path = self.base / name
            saved = path.read_text()
            path.write_text("invalid")
            self.boot()
            self.assertFalse((self.base / "events").exists())
            path.write_text(saved)

    def test_seed_restart_without_setup_and_corruption(self):
        import shutil
        source = Path(__file__).with_name("rail-firmware").read_text()
        import re
        source = re.sub(r"(?<![\w\$])/(root|rail-setup|run|etc|lib)/",
                        str(self.base) + r"/\1/", source)
        self.put("firmware", source)
        self.put("run/rail-board", "rk805")
        self.put("run/rail-seed", "")
        self.put("bin/reboot", "#!/bin/sh\necho restart >> events")
        (self.base / "bin/reboot").chmod(0o700)
        (self.base / "root").mkdir()
        identity = "frame156/rk805/gsl3676/rk915"
        self.put("rail-setup/identity", identity)
        checks = ""
        for directory in ("silead", "rockchip"):
            name = "lib/firmware/" + directory + "/blob"
            self.put("rail-setup/" + name, directory)
            checks += hashlib.sha256(directory.encode()).hexdigest() + "  " + name + "\n"
        self.put(f"etc/rail/{identity}.sha256", checks)

        def run():
            return subprocess.run(["sh", "firmware"], cwd=self.base, capture_output=True,
                                  env=dict(os.environ, PATH=f"{self.base}/bin:/usr/bin:/bin"))

        self.assertNotEqual(run().returncode, 0)
        self.assertEqual((self.base / "events").read_text(), "sync\nsync\nrestart\n")
        shutil.rmtree(self.base / "rail-setup")
        (self.base / "run/rail-seed").unlink()
        result = run()
        self.assertEqual(result.returncode, 0, result.stderr)
        ready = self.base / "run/rail-ready"
        ready.unlink()
        self.put("root/rail/v1/lib/firmware/silead/blob", "bad")
        self.assertNotEqual(run().returncode, 0)
        self.assertFalse(ready.exists())
