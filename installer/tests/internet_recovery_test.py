from __future__ import annotations

import contextlib
import importlib.util
from importlib.machinery import SourceFileLoader
import json
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "installer/lib"))

from kibaos_recovery import RecoveryBackend, RecoveryError, Target

loader = SourceFileLoader("kibaos_recovery_hotkey", str(ROOT / "installer/bin/kibaos-recovery-hotkey"))
spec = importlib.util.spec_from_loader(loader.name, loader)
hotkey = importlib.util.module_from_spec(spec)
loader.exec_module(hotkey)

gui_loader = SourceFileLoader("kibaos_recovery_gui", str(ROOT / "installer/bin/kibaos-recovery-gui"))
gui_spec = importlib.util.spec_from_loader(gui_loader.name, gui_loader)
recovery_gui = importlib.util.module_from_spec(gui_spec)
gui_loader.exec_module(recovery_gui)


def result(argv, returncode=0, stdout="", stderr=""):
    return subprocess.CompletedProcess(argv, returncode, stdout, stderr)


class FakeRunner:
    def __init__(self, devices, mounts=""):
        self.devices = devices
        self.mounts = mounts
        self.calls = []
        self.root = None

    def __call__(self, argv, input_text=None):
        self.calls.append((argv, input_text))
        if argv[0] == "lsblk":
            return result(argv, stdout=json.dumps({"blockdevices": self.devices}))
        if argv[0] == "mount":
            if self.root is not None:
                (self.root / "etc").mkdir(parents=True, exist_ok=True)
                (self.root / "boot/loader/entries").mkdir(parents=True, exist_ok=True)
                (self.root / "etc/os-release").write_text("ID=kibaos\n", encoding="utf-8")
                (self.root / "etc/pacman.conf").write_text("[options]\n", encoding="utf-8")
            return result(argv)
        if argv[0] == "efibootmgr":
            return result(argv, stdout="Boot0001 KibaOS\n")
        return result(argv)


class FixtureBackend(RecoveryBackend):
    def __init__(self, root: Path, target: Target, destination: Path):
        super().__init__(work_root=str(root / "work"), now=lambda: datetime(2026, 1, 2, tzinfo=timezone.utc))
        self.root = root
        self.target = target
        self.destination = destination

    def select_target(self, path):
        if path != self.target.path:
            raise RecoveryError("wrong target")
        return self.target

    def _validate_destination(self, destination):
        return self.destination.resolve()

    @contextlib.contextmanager
    def mounted_target(self, target, *, write=False, with_esp=False):
        yield self.root

    def _call(self, argv, input_text=None):
        if argv[0] == "efibootmgr":
            return result(argv, stdout="Boot0001 KibaOS\n")
        return result(argv)


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.base = Path(self.temp.name)
        self.mount_table = self.base / "mounts"
        self.mount_table.write_text("", encoding="utf-8")
        self.devices = [
            {
                "name": "sda", "path": "/dev/sda", "type": "disk", "children": [
                    {
                        "name": "sda1", "path": "/dev/sda1", "type": "part",
                        "fstype": "vfat", "parttype": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
                    },
                    {
                        "name": "sda2", "path": "/dev/sda2", "type": "part",
                        "fstype": "btrfs", "size": 1024 ** 3, "model": "Test SSD",
                        "uuid": "root-uuid",
                    },
                ],
            },
            {
                "name": "sdb", "path": "/dev/sdb", "type": "disk", "children": [
                    {
                        "name": "sdb1", "path": "/dev/sdb1", "type": "part",
                        "fstype": "ext4", "mountpoint": "/",
                    },
                ],
            },
            {
                "name": "loop0", "path": "/dev/loop0", "type": "loop", "fstype": "ext4",
            },
        ]

    def tearDown(self):
        self.temp.cleanup()

    def backend(self, runner=None):
        return RecoveryBackend(
            mount_table=str(self.mount_table),
            work_root=str(self.base / "work"),
            runner=runner or FakeRunner(self.devices),
        )

    def test_super_r_requires_the_chord_and_ignores_repeat(self):
        tracker = hotkey.SuperRTracker()
        self.assertFalse(tracker.event(hotkey.EV_KEY, hotkey.KEY_R, 1))
        self.assertFalse(tracker.event(hotkey.EV_KEY, 30, 1))
        self.assertTrue(tracker.event(hotkey.EV_KEY, 125, 1))
        self.assertFalse(tracker.event(hotkey.EV_KEY, hotkey.KEY_R, 2))
        tracker = hotkey.SuperRTracker()
        self.assertFalse(tracker.event(hotkey.EV_KEY, 126, 1))
        self.assertTrue(tracker.event(hotkey.EV_KEY, hotkey.KEY_R, 1))

    def test_recovery_requires_an_explicit_installation_choice(self):
        self.assertIsNone(recovery_gui.target_index_from_selection(0, 2))
        self.assertIsNone(recovery_gui.target_index_from_selection(3, 2))
        self.assertIsNone(recovery_gui.target_index_from_selection(2**32 - 1, 2))
        self.assertEqual(recovery_gui.target_index_from_selection(1, 2), 0)
        self.assertEqual(recovery_gui.target_index_from_selection(2, 2), 1)

    def test_target_listing_excludes_mounted_and_unsupported_devices(self):
        targets = self.backend().list_targets()
        self.assertEqual([target.path for target in targets], ["/dev/sda2"])
        self.assertEqual(targets[0].identity, "root-uuid")

    def test_repair_requires_confirmation_and_selects_btrfs_tool(self):
        runner = FakeRunner(self.devices)
        backend = self.backend(runner)
        with self.assertRaises(RecoveryError):
            backend.repair_filesystem("/dev/sda2", "wrong")
        message = backend.repair_filesystem("/dev/sda2", "REPAIR:/dev/sda2")
        self.assertIn("/dev/sda2", message)
        self.assertIn(["btrfs", "check", "--repair", "/dev/sda2"], [call[0] for call in runner.calls])

    def test_reinstall_uses_target_chroot_and_unmounts(self):
        runner = FakeRunner(self.devices)
        backend = self.backend(runner)
        runner.root = backend.work_root / "target"
        message = backend.reinstall_desktop("/dev/sda2", "REINSTALL:/dev/sda2")
        self.assertIn("chromiumos-ash", message)
        commands = [call[0] for call in runner.calls]
        self.assertIn([
            "arch-chroot", str(runner.root), "pacman", "-S", "--noconfirm", "chromiumos-ash"
        ], commands)
        self.assertIn(["umount", str(runner.root)], commands)

    def make_boot_fixture(self):
        root = self.base / "installed"
        (root / "boot/loader/entries").mkdir(parents=True)
        (root / "boot/EFI").mkdir(parents=True)
        (root / "boot/loader/loader.conf").write_text("default kibaos.conf\n", encoding="utf-8")
        (root / "boot/loader/entries/kibaos.conf").write_text(
            "title KibaOS\nlinux /vmlinuz-linux\ninitrd /initramfs-linux.img\n", encoding="utf-8"
        )
        (root / "boot/loader/entries/old.conf").write_text(
            "title Old\nlinux /vmlinuz-linux\n", encoding="utf-8"
        )
        (root / "boot/EFI/systemd-bootx64.efi").write_bytes(b"boot loader")
        (root / "boot/vmlinuz-linux").write_bytes(b"kernel")
        (root / "boot/initramfs-linux.img").write_bytes(b"initramfs")
        return root

    def test_backup_and_restore_preserve_kernel_and_validate_identity(self):
        root = self.make_boot_fixture()
        destination = self.base / "backups"
        destination.mkdir()
        target = Target("/dev/sda2", "sda2", "btrfs", uuid="root-uuid")
        backend = FixtureBackend(root, target, destination)
        backup = Path(backend.backup_boot_record(
            target.path, str(destination), f"BACKUP:{target.path}:{destination.resolve()}"
        ))
        manifest = json.loads((backup / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["target_id"], "root-uuid")
        self.assertTrue((backup / "loader/entries/kibaos.conf").is_file())
        self.assertTrue((backup / "EFI/systemd-bootx64.efi").is_file())
        (root / "boot/loader/entries/kibaos.conf").write_text("changed\n", encoding="utf-8")
        (root / "boot/EFI/systemd-bootx64.efi").write_bytes(b"changed")
        backend.restore_boot_record(
            target.path, str(backup), f"RESTORE:{target.path}:{backup.resolve()}"
        )
        self.assertIn("title KibaOS", (root / "boot/loader/entries/kibaos.conf").read_text(encoding="utf-8"))
        self.assertEqual((root / "boot/EFI/systemd-bootx64.efi").read_bytes(), b"boot loader")
        self.assertEqual((root / "boot/vmlinuz-linux").read_bytes(), b"kernel")
        other = Target("/dev/sdb2", "sdb2", "btrfs", uuid="other-uuid")
        with self.assertRaises(RecoveryError):
            backend._read_backup(str(backup), other)

    def test_restore_can_replace_broken_current_entries(self):
        root = self.make_boot_fixture()
        destination = self.base / "backups"
        destination.mkdir()
        target = Target("/dev/sda2", "sda2", "btrfs", uuid="root-uuid")
        backend = FixtureBackend(root, target, destination)
        backup = Path(backend.backup_boot_record(
            target.path, str(destination), f"BACKUP:{target.path}:{destination.resolve()}"
        ))
        (root / "boot/loader/entries/kibaos.conf").write_text(
            "title Broken\nlinux /missing-current-kernel\n", encoding="utf-8"
        )
        backend.restore_boot_record(
            target.path, str(backup), f"RESTORE:{target.path}:{backup.resolve()}"
        )
        self.assertIn("title KibaOS", (root / "boot/loader/entries/kibaos.conf").read_text(encoding="utf-8"))

    def test_restore_rejects_a_missing_kernel_before_replacing_loader(self):
        root = self.make_boot_fixture()
        destination = self.base / "backups"
        destination.mkdir()
        target = Target("/dev/sda2", "sda2", "btrfs", uuid="root-uuid")
        backend = FixtureBackend(root, target, destination)
        backup = Path(backend.backup_boot_record(
            target.path, str(destination), f"BACKUP:{target.path}:{destination.resolve()}"
        ))
        (root / "boot/vmlinuz-linux").unlink()
        before = (root / "boot/loader/entries/kibaos.conf").read_bytes()
        with self.assertRaises(RecoveryError):
            backend.restore_boot_record(
                target.path, str(backup), f"RESTORE:{target.path}:{backup.resolve()}"
            )
        self.assertEqual((root / "boot/loader/entries/kibaos.conf").read_bytes(), before)

    def test_backup_destination_cannot_be_root_or_recovery_ram(self):
        backend = self.backend()
        with self.assertRaises(RecoveryError):
            backend._validate_destination("/")
        with self.assertRaises(RecoveryError):
            backend._validate_destination("/run/archiso/backup")

    def test_restore_rejects_unlisted_backup_files(self):
        root = self.make_boot_fixture()
        destination = self.base / "backups"
        destination.mkdir()
        target = Target("/dev/sda2", "sda2", "btrfs", uuid="root-uuid")
        backend = FixtureBackend(root, target, destination)
        backup = Path(backend.backup_boot_record(
            target.path, str(destination), f"BACKUP:{target.path}:{destination.resolve()}"
        ))
        (backup / "loader/entries/unlisted.conf").write_text("title Bad\n", encoding="utf-8")
        with self.assertRaises(RecoveryError):
            backend._read_backup(str(backup), target)

    def test_network_requires_full_connectivity_and_hides_wifi_password(self):
        class NetworkRunner(FakeRunner):
            def __call__(self, argv, input_text=None):
                self.calls.append((argv, input_text))
                if argv[0] == "nmcli" and "general" in argv:
                    return result(argv, stdout="connected:full\n")
                if argv[0] == "nmcli" and "connect" in argv:
                    return result(argv)
                return result(argv)

        runner = NetworkRunner(self.devices)
        backend = self.backend(runner)
        self.assertTrue(backend.network_status()["connected"])
        backend.connect_wifi("Test Network", "not-in-arguments")
        wifi_call = next(call for call in runner.calls if "connect" in call[0])
        self.assertNotIn("not-in-arguments", wifi_call[0])
        self.assertEqual(wifi_call[1], "not-in-arguments\n")


if __name__ == "__main__":
    unittest.main()
