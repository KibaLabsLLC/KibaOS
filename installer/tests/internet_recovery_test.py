from __future__ import annotations

import contextlib
import hashlib
import importlib.util
from importlib.machinery import SourceFileLoader
import json
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "installer/lib"))

from kibaos_recovery import RELEASE_FINGERPRINT, RecoveryBackend, RecoveryError, Target

loader = SourceFileLoader("kibaos_recovery_hotkey", str(ROOT / "installer/bin/kibaos-recovery-hotkey"))
spec = importlib.util.spec_from_loader(loader.name, loader)
hotkey = importlib.util.module_from_spec(spec)
loader.exec_module(hotkey)

gui_loader = SourceFileLoader("kibaos_recovery_gui", str(ROOT / "installer/bin/kibaos-recovery-gui"))
gui_spec = importlib.util.spec_from_loader(gui_loader.name, gui_loader)
recovery_gui = importlib.util.module_from_spec(gui_spec)
gui_loader.exec_module(recovery_gui)

install_loader = SourceFileLoader("kibaos_recovery_install", str(ROOT / "installer/bin/kibaos-recovery-install"))
install_spec = importlib.util.spec_from_loader(install_loader.name, install_loader)
recovery_install = importlib.util.module_from_spec(install_spec)
install_loader.exec_module(recovery_install)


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


class ReleaseRunner:
    def __init__(self, iso=b"verified iso", checksum=None, valid_signature=True):
        self.iso = iso
        self.checksum = checksum or hashlib.sha256(iso).hexdigest()
        self.valid_signature = valid_signature
        self.calls = []

    def __call__(self, argv, input_text=None):
        self.calls.append((argv, input_text))
        if argv[0] == "curl":
            url = argv[-1]
            output = Path(argv[argv.index("--output") + 1])
            if url.endswith("last-iso-build-number-x86_64.txt/download"):
                data = b"890\n"
            elif url.endswith(".sha256/download"):
                data = f"{self.checksum}  kibaos-v890.iso\n".encode()
            elif url.endswith(".iso/download"):
                data = self.iso
            elif url.endswith(".sig/download"):
                data = b"signature"
            else:
                return result(argv, returncode=22, stderr="not found")
            output.write_bytes(data)
            return result(argv)
        if argv[0] == "gpgv":
            if self.valid_signature:
                return result(argv, stdout=f"[GNUPG:] VALIDSIG {RELEASE_FINGERPRINT}\n")
            return result(argv, returncode=1, stderr="bad signature")
        if argv[0] == "mount":
            destination = Path(argv[-1])
            if destination.name == "iso-mount":
                squashfs = destination / "arch/boot/x86_64/airootfs.sfs"
                squashfs.parent.mkdir(parents=True, exist_ok=True)
                squashfs.write_bytes(b"squashfs")
            elif destination.name == "root-mount":
                (destination / "etc").mkdir(parents=True, exist_ok=True)
                (destination / "etc/os-release").write_text("ID=kibaos\n", encoding="utf-8")
                (destination / "usr").mkdir(exist_ok=True)
                (destination / "etc/kibaos/secure-boot").mkdir(parents=True, exist_ok=True)
                (destination / "etc/kibaos/secure-boot/db.key").write_text("test key", encoding="utf-8")
                (destination / "etc/kibaos/secure-boot/db.pem").write_text("test cert", encoding="utf-8")
            return result(argv)
        if argv[0] == "umount":
            return result(argv)
        return result(argv, returncode=99, stderr="unexpected command")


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

    def test_reinstall_maps_a_partition_to_its_whole_disk(self):
        disk = self.backend().disk_for_target("/dev/sda2")
        self.assertEqual(disk.path, "/dev/sda")
        self.assertEqual(disk.name, "sda")

    def test_recovery_wrapper_does_not_remove_a_still_mounted_image(self):
        work = self.base / "work"
        (work / "iso-mount").mkdir(parents=True)
        (work / "root-mount").mkdir()
        with mock.patch.object(recovery_install.os.path, "ismount", return_value=True), \
                mock.patch.object(recovery_install.shutil, "rmtree") as remove:
            recovery_install.cleanup_work_root(work)
            remove.assert_not_called()
        with mock.patch.object(recovery_install.os.path, "ismount", return_value=False), \
                mock.patch.object(recovery_install.shutil, "rmtree") as remove:
            recovery_install.cleanup_work_root(work)
            remove.assert_called_once_with(work, ignore_errors=True)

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

    def test_release_image_requires_both_signatures_and_matching_checksum(self):
        runner = ReleaseRunner()
        backend = self.backend(runner)
        image = backend.download_and_verify_image(build="890", base_url="https://mirror.invalid")
        self.assertEqual(image.name, "kibaos-v890.iso")
        self.assertEqual(image.sha256, hashlib.sha256(runner.iso).hexdigest())
        self.assertTrue(image.path.is_file())
        self.assertEqual(
            len([call for call in runner.calls if call[0][0] == "gpgv"]), 2
        )

    def test_release_image_rejects_a_tampered_download_and_removes_it(self):
        runner = ReleaseRunner(checksum="0" * 64)
        backend = self.backend(runner)
        with self.assertRaises(RecoveryError):
            backend.download_and_verify_image(build="890", base_url="https://mirror.invalid")
        self.assertFalse(any(path.name.startswith("release-") for path in backend.work_root.iterdir()))

    def test_release_image_rejects_a_bad_signature_before_downloading_iso(self):
        runner = ReleaseRunner(valid_signature=False)
        backend = self.backend(runner)
        with self.assertRaises(RecoveryError):
            backend.download_and_verify_image(build="890", base_url="https://mirror.invalid")
        self.assertFalse(any(call[0][0] == "curl" and call[0][-1].endswith(".iso/download") for call in runner.calls))

    def test_verified_image_mounts_read_only_and_provides_installer_environment(self):
        runner = ReleaseRunner()
        backend = self.backend(runner)
        image = backend.download_and_verify_image(build="890", base_url="https://mirror.invalid")
        with backend.mounted_verified_image(image) as root:
            environment = backend.installer_environment(root)
            self.assertEqual(environment["KIBAOS_LIVE_ROOTFS"], str(root))
            self.assertIn("KIBAOS_SECURE_BOOT_KEY", environment)
            self.assertIn("KIBAOS_SECURE_BOOT_CERT", environment)
        mounts = [call[0] for call in runner.calls if call[0][0] == "mount"]
        self.assertTrue(all("loop,ro" in call for call in mounts))
        self.assertEqual(len([call for call in runner.calls if call[0][0] == "umount"]), 2)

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
