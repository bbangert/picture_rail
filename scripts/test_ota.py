import hashlib
import os
import shutil
import signal
import subprocess
import sys
import time
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import hardware
import release_inventory


class Fixtures(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)

    def test_profiles(self):
        self.assertEqual(len(hardware.PROFILES), 4)
        for identity, inventory in hardware.PROFILES.items():
            with self.subTest(identity=identity):
                files = {path: (identity + path).encode() for path in inventory}
                specs = {path: (len(data), hashlib.sha256(data).hexdigest())
                         for path, data in files.items()}
                root = self.root / identity
                root.parent.mkdir(parents=True, exist_ok=True)
                hardware.export(files, root)
                with patch.dict(hardware.PROFILES, {identity: specs}):
                    self.assertEqual(hardware.verify(root, identity), files)
                    self.assertEqual(hardware.verify(root / "lib" / "..", identity), files)
                    path = root / next(iter(files))
                    path.write_bytes(b'x' * path.stat().st_size)
                    with self.assertRaises(ValueError):
                        hardware.verify(root, identity)
                    path.unlink()
                    with self.assertRaises(FileNotFoundError):
                        hardware.verify(root, identity)
                    path.symlink_to(__file__)
                    with self.assertRaises(ValueError):
                        hardware.verify(root, identity)

    def test_squashfs_inventory(self):
        tree = self.root / "tree"
        image = self.root / "rootfs"
        identity = "frame156/rk805/gsl3676/rk915"
        inventory = tree / f"etc/rail/{identity}.sha256"
        inventory.parent.mkdir(parents=True)
        expected = "".join(f"{digest}  {name}\n"
                           for name, (_, digest) in hardware.PROFILES[identity].items()
                           if name.startswith("lib/"))

        def inspect():
            subprocess.run(["mksquashfs", tree, image, "-noappend", "-quiet", "-no-progress",
                            "-processors", "1"], check=True)
            listing = subprocess.check_output(["unsquashfs", "-ll", image], text=True)
            return release_inventory.check_entries(image, listing)

        inventory.write_text(expected)
        self.assertIn(f"squashfs-root/etc/rail/{identity}.sha256", inspect())
        inventory.write_text("X" + expected[1:])
        with self.assertRaises(ValueError):
            inspect()
        inventory.unlink()
        inventory.symlink_to("/etc/passwd")
        with self.assertRaises(ValueError):
            inspect()
        inventory.unlink()
        inventory.write_text(expected)
        for name in ("etc/rail/frame156/unexpected", "lib/firmware/silead/gsl3676.fw",
                     "lib/firmware/unknown.bin", "rail-setup/token"):
            path = tree / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"private")
            with self.subTest(name=name), self.assertRaises(ValueError):
                inspect()
            path.unlink()

    def ota_build(self):
        from importlib.machinery import SourceFileLoader
        from importlib.util import module_from_spec, spec_from_loader
        loader = SourceFileLoader("ota_build", str(Path(__file__).with_name("ota-build")))
        build = module_from_spec(spec_from_loader("ota_build", loader))
        loader.exec_module(build)
        return build

    def test_work_folder_goes_after_a_build_unless_kept(self):
        build = self.ota_build()
        with build.work_folder(False) as work:
            locked = work / "tree/locked"
            locked.mkdir(parents=True)
            (locked / "file").write_text("built")
            locked.chmod(0o500)
            closed = work / "closed/below"
            closed.mkdir(parents=True)
            (closed / "file").write_text("built")
            closed.chmod(0)
            closed.parent.chmod(0)
        self.assertFalse(work.exists())
        with self.assertRaises(RuntimeError):
            with build.work_folder(False) as failed:
                raise RuntimeError("the build failed")
        self.assertFalse(failed.exists())
        with build.work_folder(True) as kept:
            pass
        self.assertTrue(kept.is_dir())
        kept.rmdir()

    def test_work_folder_removal_leaves_its_parent_as_it_is(self):
        build = self.ota_build()
        parent = self.root / "tmp"
        parent.mkdir()
        parent.chmod(0o1777)
        with patch.object(tempfile, "mkdtemp", lambda **_options: str(parent / "rail-closed")):
            (parent / "rail-closed").mkdir()
            with build.work_folder(False) as work:
                (work / "file").write_text("built")
                work.chmod(0)
        self.assertFalse(work.exists())
        self.assertEqual(parent.stat().st_mode & 0o7777, 0o1777)

    def test_work_folder_removal_follows_no_link(self):
        build = self.ota_build()
        outside = self.root / "outside"
        outside.write_text("the owner's")
        outside.chmod(0o640)
        with build.work_folder(False) as work:
            locked = work / "locked"
            locked.mkdir()
            (locked / "link").symlink_to(outside)
            (locked / "nowhere").symlink_to(self.root / "missing")
            locked.chmod(0o500)
        self.assertFalse(work.exists())
        self.assertEqual(outside.stat().st_mode & 0o777, 0o640)
        self.assertEqual(outside.read_text(), "the owner's")

    def test_work_folder_stays_when_its_files_could_not_be_copied_out(self):
        build = self.ota_build()
        work = self.root / "work"
        (work / "_build/pf1007l_prod/nerves/images").mkdir(parents=True)
        (work / "_build/pf1007l_prod/nerves/images/picture_rail.fw").write_bytes(b"firmware")
        taken = self.root / "taken"
        taken.write_text("a file")
        with self.assertRaises(build.Undelivered):
            with build.work_folder(False) as made:
                build.deliver(work, taken / "below")
        self.assertTrue(made.is_dir())
        made.rmdir()

    def test_a_copy_stopped_part_way_keeps_the_build(self):
        build = self.ota_build()
        work = self.root / "work"
        (work / "provenance.json").parent.mkdir(parents=True)
        (work / "provenance.json").write_text("{}")
        out = self.root / "out"
        out.mkdir()
        (out / "provenance.json").write_text("the last build's")
        for stop in (KeyboardInterrupt, SystemExit(143), OSError("no room")):
            with patch.object(Path, "read_bytes", side_effect=stop):
                with self.assertRaises(build.Undelivered):
                    with build.work_folder(False) as made:
                        build.deliver(work, out)
            self.assertTrue(made.is_dir())
            made.rmdir()
            # and the copy from before is as it was, with nothing left beside it
            self.assertEqual((out / "provenance.json").read_text(), "the last build's")
            self.assertEqual([path.name for path in out.iterdir()], ["provenance.json"])

    def test_a_stop_while_looking_for_the_files_keeps_the_build(self):
        build = self.ota_build()
        work = self.root / "work"
        work.mkdir()
        with patch.object(Path, "glob", side_effect=SystemExit(143)):
            with self.assertRaises(build.Undelivered):
                with build.work_folder(False) as made:
                    build.deliver(work, self.root / "out")
        self.assertTrue(made.is_dir())
        made.rmdir()

    def test_a_failed_step_leaves_nothing_running(self):
        build = self.ota_build()
        mark = self.root / "pid"
        with self.assertRaises(subprocess.CalledProcessError):
            build.run(["sh", "-c", f"sleep 60 & echo $! > {mark}; exit 3"])
        left = int(mark.read_text())
        for _ in range(50):
            try:
                os.kill(left, 0)
            except ProcessLookupError:
                break
            time.sleep(0.1)
        else:
            self.fail("what the step started is still running")

    def test_told_to_stop_while_removing_the_folder_it_finishes(self):
        build = self.ota_build()
        seen = []

        signals = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)

        def removal(path, **_options):
            seen.extend(signal.getsignal(number) for number in signals)
            os.rmdir(path)

        before = [signal.getsignal(number) for number in signals]
        with patch.object(shutil, "rmtree", removal):
            with build.work_folder(False) as work:
                pass
        self.assertEqual(seen, [signal.SIG_IGN] * 3)
        self.assertFalse(work.exists())
        self.assertEqual([signal.getsignal(number) for number in signals], before)

    def test_a_stopped_build_removes_its_folder_and_what_it_started(self):
        script = Path(__file__).with_name("ota-build")
        program = (
            "import sys, signal, os\n"
            "from importlib.machinery import SourceFileLoader\n"
            "from importlib.util import module_from_spec, spec_from_loader\n"
            f"loader = SourceFileLoader('ota_build', {str(script)!r})\n"
            "build = module_from_spec(spec_from_loader('ota_build', loader))\n"
            "loader.exec_module(build)\n"
            "with build.work_folder(False) as work:\n"
            "    print(work, flush=True)\n"
            "    build.run(['sh', '-c', 'echo $$; sleep 60 & wait'], stdout=sys.stdout)\n")
        process = subprocess.Popen([sys.executable, "-c", program], stdout=subprocess.PIPE, text=True,
                                   cwd=Path(__file__).parent)
        work, step = Path(process.stdout.readline().strip()), int(process.stdout.readline())
        self.assertTrue(work.is_dir())
        process.terminate()
        self.assertEqual(process.wait(timeout=20), 128 + 15)
        process.stdout.close()
        self.assertFalse(work.exists())
        with self.assertRaises(ProcessLookupError):
            os.killpg(step, 0)

    def test_delivers_the_firmware_and_its_record(self):
        build = self.ota_build()
        work = self.root / "work"
        image = work / "_build/frame156_prod/nerves/images/picture_rail.fw"
        image.parent.mkdir(parents=True)
        image.write_bytes(b"firmware")
        (work / "provenance.json").write_text("{}")
        output = self.root / "out/there"
        made = build.deliver(work, output)
        self.assertEqual(sorted(path.name for path in made), ["picture_rail.fw", "provenance.json"])
        self.assertEqual((output / "picture_rail.fw").read_bytes(), b"firmware")
        self.assertEqual(output.stat().st_mode & 0o777, 0o700)
        # a folder others may read, and a copy already there that they could
        shared = self.root / "shared"
        shared.mkdir(mode=0o755)
        (shared / "picture_rail.fw").write_bytes(b"older")
        (shared / "picture_rail.fw").chmod(0o644)
        build.deliver(work, shared)
        self.assertEqual((shared / "picture_rail.fw").read_bytes(), b"firmware")
        self.assertEqual((shared / "picture_rail.fw").stat().st_mode & 0o777, 0o600)
        # another build's unfinished copy in the same folder is not touched
        other = shared / "picture_rail.fw.other.part"
        other.write_bytes(b"half")
        build.deliver(work, shared)
        self.assertEqual(other.read_bytes(), b"half")
        self.assertEqual(sorted(path.name for path in shared.iterdir()),
                         ["picture_rail.fw", "picture_rail.fw.other.part", "provenance.json"])

    def test_an_output_folder_holds_one_build_and_no_part_of_another(self):
        build = self.ota_build()
        out = self.root / "out"
        out.mkdir()
        (out / "picture_rail.fw").write_bytes(b"a full build's")
        (out / "provenance.json").write_text("a full build's")
        # a candidate makes no firmware: the one there would be beside its record
        work = self.root / "work"
        work.mkdir()
        (work / "provenance.json").write_text("a candidate's")
        (work / "baseline.json").write_text("{}")
        build.deliver(work, out)
        self.assertEqual(sorted(path.name for path in out.iterdir()), ["baseline.json", "provenance.json"])
        self.assertEqual((out / "provenance.json").read_text(), "a candidate's")

    def test_a_rename_that_fails_puts_the_folder_back_as_it_was(self):
        build = self.ota_build()
        out = self.root / "out"
        out.mkdir()
        (out / "picture_rail.fw").write_bytes(b"the last build's")
        (out / "provenance.json").write_text("the last build's")
        work = self.root / "work"
        image = work / "_build/pf1007l_prod/nerves/images/picture_rail.fw"
        image.parent.mkdir(parents=True)
        image.write_bytes(b"new")
        (work / "provenance.json").write_text("new")
        replace = os.replace

        def refuse(source, to):
            # the firmware goes in, and then its record does not
            if str(source).endswith(".part") and Path(to).name == "provenance.json":
                raise OSError("no room")
            replace(source, to)

        with patch.object(os, "replace", refuse):
            with self.assertRaises(build.Undelivered):
                build.deliver(work, out)
        self.assertEqual(sorted(path.name for path in out.iterdir()), ["picture_rail.fw", "provenance.json"])
        self.assertEqual((out / "picture_rail.fw").read_bytes(), b"the last build's")
        self.assertEqual((out / "provenance.json").read_text(), "the last build's")

    def test_two_builds_copy_out_one_after_the_other(self):
        import fcntl
        import threading
        build = self.ota_build()
        work = self.root / "work"
        work.mkdir()
        (work / "provenance.json").write_text("{}")
        out = self.root / "out"
        out.mkdir()
        (out / "provenance.json").write_text("the other build's")
        # another build holds the folder while it puts its files in place
        held = os.open(out, os.O_RDONLY)
        fcntl.flock(held, fcntl.LOCK_EX)
        copying = threading.Thread(target=build.deliver, args=(work, out))
        copying.start()
        copying.join(0.5)
        self.assertTrue(copying.is_alive())
        self.assertEqual((out / "provenance.json").read_text(), "the other build's")
        os.close(held)
        copying.join(10)
        self.assertFalse(copying.is_alive())
        self.assertEqual((out / "provenance.json").read_text(), "{}")

    def test_a_build_waiting_for_the_folder_can_be_stopped(self):
        import fcntl
        script = Path(__file__).with_name("ota-build")
        out = self.root / "out"
        out.mkdir()
        held = os.open(out, os.O_RDONLY)
        fcntl.flock(held, fcntl.LOCK_EX)
        program = (
            "import signal, sys\n"
            "from pathlib import Path\n"
            "from importlib.machinery import SourceFileLoader\n"
            "from importlib.util import module_from_spec, spec_from_loader\n"
            f"loader = SourceFileLoader('ota_build', {str(script)!r})\n"
            "build = module_from_spec(spec_from_loader('ota_build', loader))\n"
            "loader.exec_module(build)\n"
            "signal.signal(signal.SIGTERM, build.stopped)\n"
            "print('waiting', flush=True)\n"
            f"build.publish(Path({str(out)!r}), [])\n")
        process = subprocess.Popen([sys.executable, "-c", program], stdout=subprocess.PIPE, text=True,
                                   cwd=Path(__file__).parent)
        try:
            self.assertEqual(process.stdout.readline().strip(), "waiting")
            time.sleep(0.5)
            self.assertIsNone(process.poll())
            process.terminate()
            self.assertEqual(process.wait(timeout=10), 128 + 15)
        finally:
            process.kill()
            process.stdout.close()
            os.close(held)

    def test_a_full_build_says_where_its_firmware_goes(self):
        script = Path(__file__).with_name("ota-build")
        env = {key: value for key, value in os.environ.items() if key != "GITHUB_ACTIONS"}
        result = subprocess.run([sys.executable, script, "pf1007l", "release"],
                                capture_output=True, text=True, timeout=60, env=env)
        self.assertEqual(result.returncode, 2)
        self.assertIn("or --keep-work to keep the build's folder", result.stderr)

    def test_checks_before_start_stay_off_the_console(self):
        build = self.ota_build()
        lines = build.preinit("#!/bin/sh\nmodprobe radio\n").splitlines()
        self.assertEqual(lines[0], "#!/bin/sh")
        self.assertEqual(lines[-1], "modprobe radio")
        self.assertEqual([line.split()[0] for line in lines[1:3]],
                         ["/usr/sbin/rail-storage", "/usr/sbin/rail-firmware"])
        for line in lines[1:3]:
            self.assertTrue(line.endswith(" </dev/null >/dev/null 2>&1 || exit 1"), line)

    def test_developer_ssh_configuration(self):
        tree = self.root / "tree"
        image = self.root / "rootfs"
        config = tree / "srv/erlang/releases/0.1.0/sys.config"
        config.parent.mkdir(parents=True)

        def check():
            subprocess.run(["mksquashfs", tree, image, "-noappend", "-quiet", "-no-progress",
                            "-processors", "1"], check=True)
            listing = subprocess.check_output(["unsquashfs", "-ll", image], text=True)
            release_inventory.check_config(image, release_inventory.check_entries(image, listing))

        with self.assertRaises(ValueError):
            check()
        config.write_text("[{picture_rail,[{ssh,true},{ota,true}]}].\n")
        check()
        for developer in ('{ssh_authorized_keys,[<<"ssh-ed25519 AAAA me@laptop">>]}',
                          "{ssh_firmware_upload,true}",
                          '{nerves_ssh,[{authorized_keys,[]}]}',
                          '<<"ssh-rsa AAAA">>'):
            config.write_text("[{picture_rail,[{ssh,true}," + developer + "]}].\n")
            with self.subTest(developer=developer), self.assertRaises(ValueError):
                check()
        config.write_text("[].\n")
        other = tree / "srv/erlang/releases/0.0.9/sys.config"
        other.parent.mkdir()
        other.write_text("[].\n")
        with self.assertRaises(ValueError):
            check()

    def test_require_complete_matching_profiles(self):
        paths = {"squashfs-root/etc/rail/" + key + ".sha256" for key in hardware.PROFILES}
        for target in ("frame156", "pf1007l"):
            expected = {path for path in paths if f"/{target}/" in path}
            release_inventory.check_profiles(expected, target)
            for bad in (set(), paths, paths - expected, expected - {min(expected)}):
                with self.assertRaises(ValueError):
                    release_inventory.check_profiles(bad, target)

    def test_unknown(self):
        with self.assertRaises(ValueError):
            hardware.verify(self.root, "unknown")

    def test_reject_extra_member(self):
        fw = self.root / "candidate.fw"
        with zipfile.ZipFile(fw, "w") as archive:
            for name in ("meta.conf", "data/rootfs.img", "data/setup"):
                archive.writestr(name, b"fake")
        with self.assertRaises(ValueError):
            release_inventory.inspect(fw)

    def test_sparse_device(self):
        disk = self.root / "media"
        with disk.open("w+b") as media:
            media.truncate(61071360 * 512)
            media.seek(73728 * 512)
            media.write(b"nerves_fw_active=a\0nerves_fw_validated=1\0")
            media.seek(73728 * 512)
            self.assertEqual(media.read(18), b"nerves_fw_active=a")


if __name__ == "__main__":
    unittest.main()
