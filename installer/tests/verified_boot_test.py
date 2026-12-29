from __future__ import annotations

import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "installer/lib"))

from kibaos_verified_boot import VerifiedBoot, VerifiedBootError, VerityDevice


def result(argv, returncode=0, stdout="", stderr=""):
    return subprocess.CompletedProcess(argv, returncode, stdout, stderr)


class FakeRunner:
    def __init__(self, bad_signature=False):
        self.calls = []
        self.bad_signature = bad_signature

    def __call__(self, argv):
        self.calls.append(argv)
        if argv[0] == "veritysetup":
            action = argv[1]
            if action == "format":
                root_file = next(item.split("=", 1)[1] for item in argv if item.startswith("--root-hash-file="))
                Path(root_file).write_text("a" * 64, encoding="ascii")
            elif action == "dump":
                return result(argv, stdout="Salt:            \t0123456789abcdef\nRoot hash:      \t" + "a" * 64 + "\n")
            return result(argv)
        if argv[0] == "blkid":
            return result(argv, stdout="00000000-0000-0000-0000-000000000001\n")
        if argv[0] == "mount":
            destination = Path(argv[-1])
            (destination / "etc").mkdir(parents=True, exist_ok=True)
            (destination / "usr").mkdir(exist_ok=True)
            (destination / "etc/os-release").write_text("ID=kibaos\n", encoding="utf-8")
            return result(argv)
        if argv[0] == "ukify":
            output = Path(argv[argv.index("--output") + 1])
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_bytes(b"signed-uki")
            return result(argv)
        if argv[0] == "sbverify":
            return result(argv, returncode=1 if self.bad_signature else 0, stderr="bad signature" if self.bad_signature else "")
        return result(argv)


class RecoveryCopyBoot(VerifiedBoot):
    def copy_live_root(self, source, destination):
        (destination / "etc/systemd/system").mkdir(parents=True, exist_ok=True)
        (destination / "etc/os-release").write_text("ID=kibaos\n", encoding="utf-8")
        (destination / "usr").mkdir(exist_ok=True)
        (destination / "etc/kibaos/secure-boot").mkdir(parents=True, exist_ok=True)
        (destination / "etc/kibaos/secure-boot/db.key").write_text("private-test-key", encoding="utf-8")


class VerifiedBootTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.base = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def device(self, name="kibaos-root"):
        return VerityDevice(
            name, f"/dev/{name}-data", f"/dev/{name}-hash", "a" * 64,
            "0123456789abcdef", f"/dev/disk/by-partuuid/{name}-data",
            f"/dev/disk/by-partuuid/{name}-hash",
        )

    def test_format_verity_reads_hash_and_salt_and_verifies(self):
        runner = FakeRunner()
        boot = VerifiedBoot(runner)
        device = boot.format_verity("kibaos-root", "/dev/root-data", "/dev/root-hash", self.base)
        self.assertEqual(device.root_hash, "a" * 64)
        self.assertEqual(device.salt, "0123456789abcdef")
        self.assertIn(["veritysetup", "verify", "/dev/root-data", "/dev/root-hash", "a" * 64], runner.calls)
        self.assertTrue(any(call[:2] == ["veritysetup", "format"] for call in runner.calls))

    def test_normal_and_recovery_cmdlines_have_distinct_fallbacks(self):
        boot = VerifiedBoot(FakeRunner())
        normal = self.device()
        recovery = self.device("kibaos-recovery")
        normal_cmdline = boot.command_line(normal, recovery, "normal", "quiet")
        recovery_cmdline = boot.command_line(normal, recovery, "recovery", "quiet")
        self.assertIn("kibaos_recovery_roothash=" + recovery.root_hash, normal_cmdline)
        self.assertIn("kibaos_boot=recovery", recovery_cmdline)
        self.assertNotIn("kibaos_recovery_roothash=", recovery_cmdline)
        self.assertIn("root=/dev/mapper/kibaos-recovery", recovery_cmdline)

    def test_extra_options_cannot_override_verity_metadata(self):
        boot = VerifiedBoot(FakeRunner())
        with self.assertRaises(VerifiedBootError):
            boot.command_line(self.device(), self.device("kibaos-recovery"), "normal", "root=/dev/sda")
        with self.assertRaises(VerifiedBootError):
            boot.command_line(self.device(), self.device("kibaos-recovery"), "normal", "kibaos_boot=recovery")

    def test_uki_signing_places_microcode_before_initramfs_and_verifies(self):
        runner = FakeRunner()
        boot = VerifiedBoot(runner)
        output = self.base / "uki.efi"
        boot.build_uki(
            self.device(), self.device("kibaos-recovery"), "normal",
            self.base / "vmlinuz", self.base / "initramfs", self.base / "microcode",
            self.base / "os-release", self.base / "key", self.base / "cert", output, "quiet",
        )
        command = next(call for call in runner.calls if call[0] == "ukify")
        self.assertLess(command.index(str(self.base / "microcode")), command.index(str(self.base / "initramfs")))
        self.assertIn("--microcode", command)
        self.assertIn("--secureboot-private-key", command)
        self.assertIn(["sbverify", "--cert", str(self.base / "cert"), str(output)], runner.calls)
        self.assertEqual(hashlib.sha256(output.read_bytes()).hexdigest(), hashlib.sha256(b"signed-uki").hexdigest())

    def test_install_writes_only_signed_entries_and_removes_private_recovery_key(self):
        runner = FakeRunner()
        boot = RecoveryCopyBoot(runner)
        live = self.base / "live"
        (live / "etc").mkdir(parents=True)
        (live / "usr").mkdir()
        (live / "etc/os-release").write_text("ID=kibaos\n", encoding="utf-8")
        esp = self.base / "esp"
        (esp / "loader/entries").mkdir(parents=True)
        (esp / "loader/entries/old.conf").write_text("unsigned", encoding="utf-8")
        (esp / "vmlinuz-linux").write_bytes(b"kernel")
        (esp / "initramfs-linux.img").write_bytes(b"initramfs")
        key = self.base / "key"
        cert = self.base / "cert"
        key.write_text("private-test-key", encoding="utf-8")
        cert.write_text("public-test-cert", encoding="utf-8")
        report = boot.install(
            root_data="/dev/root-data", root_hash_device="/dev/root-hash",
            recovery_data="/dev/recovery-data", recovery_hash_device="/dev/recovery-hash",
            esp_device="/dev/esp", esp_mount=esp, live_root=live, key=key, cert=cert,
            work=self.base / "work",
        )
        self.assertEqual({path.name for path in (esp / "loader/entries").iterdir()}, {"kibaos.conf", "kibaos-recovery.conf"})
        self.assertIn("editor no", (esp / "loader/loader.conf").read_text(encoding="utf-8"))
        self.assertNotIn("private-test-key", (esp / "loader/uki/verified-boot.json").read_text(encoding="utf-8"))
        self.assertEqual(report["schema"], 1)
        self.assertFalse((self.base / "work/recovery-root/etc/kibaos/secure-boot/db.key").exists())

    def test_failed_signature_leaves_no_unsigned_boot_entries(self):
        boot = RecoveryCopyBoot(FakeRunner(bad_signature=True))
        live = self.base / "live"
        (live / "etc").mkdir(parents=True)
        (live / "usr").mkdir()
        (live / "etc/os-release").write_text("ID=kibaos\n", encoding="utf-8")
        esp = self.base / "esp"
        (esp / "loader/entries").mkdir(parents=True)
        (esp / "loader/entries/old.conf").write_text("unsigned", encoding="utf-8")
        (esp / "vmlinuz-linux").write_bytes(b"kernel")
        (esp / "initramfs-linux.img").write_bytes(b"initramfs")
        key = self.base / "key"
        cert = self.base / "cert"
        key.write_text("private", encoding="utf-8")
        cert.write_text("public", encoding="utf-8")
        with self.assertRaises(VerifiedBootError):
            boot.install(
                root_data="/dev/root-data", root_hash_device="/dev/root-hash",
                recovery_data="/dev/recovery-data", recovery_hash_device="/dev/recovery-hash",
                esp_device="/dev/esp", esp_mount=esp, live_root=live, key=key, cert=cert,
                work=self.base / "work",
            )
        self.assertFalse((esp / "loader/entries").exists())
        self.assertEqual((esp / "loader/loader.conf").read_text(encoding="utf-8"), "editor no\n")

    def test_initramfs_hook_never_offers_an_unverified_rescue_shell(self):
        hook = (ROOT / "installer/archiso/airootfs/usr/lib/initcpio/install/kibaos-verity").read_text(encoding="utf-8")
        self.assertIn("mount_handler=kibaos_verity_mount", hook)
        self.assertIn("poweroff -f", hook)
        self.assertNotIn("launch_interactive_shell", hook)
        self.assertIn("kibaos_verity_recovery", hook)


if __name__ == "__main__":
    unittest.main()
