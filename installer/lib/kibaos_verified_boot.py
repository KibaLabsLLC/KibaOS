from __future__ import annotations

import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess


UUID_RE = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")


class VerifiedBootError(RuntimeError):
    pass


class VerityDevice:
    def __init__(self, name: str, data: str, hash_device: str, root_hash: str, salt: str,
                 data_spec: str, hash_spec: str):
        self.name = name
        self.data = data
        self.hash_device = hash_device
        self.root_hash = root_hash
        self.salt = salt
        self.data_spec = data_spec
        self.hash_spec = hash_spec


def _run_result(argv: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(argv, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)


def _format_error(argv: list[str], result: subprocess.CompletedProcess[str]) -> str:
    detail = (result.stderr or result.stdout or "").strip()
    return f"{' '.join(argv)}: {detail or 'command failed'}"


class VerifiedBoot:
    def __init__(self, runner=None):
        self.runner = runner or _run_result

    def run(self, argv: list[str]) -> str:
        result = self.runner(argv)
        if result.returncode != 0:
            raise VerifiedBootError(_format_error(argv, result))
        return result.stdout or ""

    def uuid_spec(self, device: str) -> str:
        result = self.runner(["blkid", "-s", "PARTUUID", "-o", "value", device])
        if result.returncode == 0:
            value = (result.stdout or "").strip()
            if UUID_RE.fullmatch(value):
                return f"/dev/disk/by-partuuid/{value}"
        result = self.runner(["blkid", "-s", "UUID", "-o", "value", device])
        if result.returncode == 0:
            value = (result.stdout or "").strip()
        else:
            value = ""
        return f"UUID={value}" if UUID_RE.fullmatch(value or "") else device

    def format_verity(self, name: str, data: str, hash_device: str, work: Path) -> VerityDevice:
        work.mkdir(parents=True, exist_ok=True)
        root_hash_file = work / f"{name}.root-hash"
        self.run([
            "veritysetup", "format", "--format=1", "--hash=sha256",
            "--data-block-size=4096", "--hash-block-size=4096",
            f"--root-hash-file={root_hash_file}", data, hash_device,
        ])
        try:
            root_hash = root_hash_file.read_text(encoding="ascii").strip()
        except OSError as exc:
            raise VerifiedBootError(f"veritysetup did not write {name} root hash") from exc
        if not re.fullmatch(r"[0-9a-fA-F]{64}", root_hash):
            raise VerifiedBootError(f"veritysetup returned an invalid {name} root hash")
        dump = self.run(["veritysetup", "dump", hash_device])
        salt_match = re.search(r"(?m)^Salt:\s*([0-9a-fA-F]+)\s*$", dump)
        if salt_match is None:
            raise VerifiedBootError(f"could not read the {name} verity salt")
        salt = salt_match.group(1).lower()
        if len(salt) % 2:
            raise VerifiedBootError(f"veritysetup returned an invalid {name} salt")
        self.run(["veritysetup", "verify", data, hash_device, root_hash])
        return VerityDevice(
            name, data, hash_device, root_hash, salt,
            self.uuid_spec(data), self.uuid_spec(hash_device),
        )

    def check_read_only(self, device: VerityDevice, work: Path) -> None:
        verify_name = f"{device.name}-verify"
        mountpoint = work / f"{device.name}-mount"
        mountpoint.mkdir(parents=True, exist_ok=True)
        opened = False
        mounted = False
        error = None
        try:
            self.run([
                "veritysetup", "open", "--format=1", "--hash=sha256",
                "--data-block-size=4096", "--hash-block-size=4096",
                f"--salt={device.salt}", device.data, verify_name, device.hash_device,
                device.root_hash,
            ])
            opened = True
            self.run(["mount", "-o", "ro,subvol=@", f"/dev/mapper/{verify_name}", str(mountpoint)])
            mounted = True
            if not (mountpoint / "etc/os-release").is_file() or not (mountpoint / "usr").is_dir():
                raise VerifiedBootError(f"verified {device.name} root is incomplete")
        except Exception as exc:
            error = exc
            raise
        finally:
            body_failed = error is not None
            if mounted:
                try:
                    self.run(["umount", str(mountpoint)])
                except Exception as exc:
                    if error is None:
                        error = exc
            if opened:
                try:
                    self.run(["veritysetup", "close", verify_name])
                except Exception as exc:
                    if error is None:
                        error = exc
            if error is not None and not body_failed:
                raise error

    def copy_live_root(self, source: Path, destination: Path) -> None:
        destination.mkdir(parents=True, exist_ok=True)
        excludes = [
            "./proc", "./sys", "./dev", "./run", "./tmp", "./etc/pacman.d/gnupg",
            "./var/cache/pacman/pkg", "./etc/machine-id", "./var/lib/dbus/machine-id",
            "./home/liveuser", "./root/.gnupg",
        ]
        source_command = ["tar", "-C", str(source), "--xattrs", "--acls", "--numeric-owner"]
        source_command += [f"--exclude={item}" for item in excludes]
        source_command += ["-cf", "-", "."]
        destination_command = ["tar", "-C", str(destination), "--xattrs", "--acls", "--numeric-owner", "-xpf", "-"]
        try:
            source_process = subprocess.Popen(source_command, stdout=subprocess.PIPE)
            destination_process = subprocess.Popen(destination_command, stdin=source_process.stdout)
            source_process.stdout.close()
            destination_process.communicate()
            source_status = source_process.wait()
        except OSError as exc:
            raise VerifiedBootError("could not copy the recovery live root") from exc
        if source_status != 0 or destination_process.returncode != 0:
            raise VerifiedBootError("could not copy the recovery live root")

    def configure_recovery(self, root: Path) -> None:
        etc = root / "etc/systemd/system"
        wants = etc / "multi-user.target.wants"
        wants.mkdir(parents=True, exist_ok=True)
        for name in (
            "kibaos-live-desktop.service", "kibaos-installer-autostart.service",
            "kibaos-installer-serial.service",
        ):
            link = wants / name
            if link.is_symlink() or link.exists():
                link.unlink()
            (etc / name).unlink(missing_ok=True)
            (etc / name).symlink_to("/dev/null")
        recovery_link = wants / "kibaos-internet-recovery.service"
        if recovery_link.is_symlink() or recovery_link.exists():
            recovery_link.unlink()
        recovery_link.symlink_to("/etc/systemd/system/kibaos-internet-recovery.service")
        (root / "etc/fstab").write_text("", encoding="utf-8")
        (root / "etc/kibaos/secure-boot/db.key").unlink(missing_ok=True)
        (root / "etc/kernel/secure-boot-private-key.pem").unlink(missing_ok=True)

    def prepare_recovery(self, data: str, live_root: Path, work: Path) -> None:
        staging = work / "recovery-staging"
        root = work / "recovery-root"
        staging.mkdir(parents=True, exist_ok=True)
        root.mkdir(parents=True, exist_ok=True)
        mounted_staging = False
        mounted_root = False
        error = None
        try:
            self.run(["mount", str(data), str(staging)])
            mounted_staging = True
            self.run(["btrfs", "subvolume", "create", str(staging / "@")])
            self.run(["umount", str(staging)])
            mounted_staging = False
            self.run(["mount", "-o", "subvol=@", str(data), str(root)])
            mounted_root = True
            self.copy_live_root(live_root, root)
            self.configure_recovery(root)
        except Exception as exc:
            error = exc
            raise
        finally:
            body_failed = error is not None
            if mounted_root:
                try:
                    self.run(["umount", "-R", str(root)])
                except Exception as exc:
                    if error is None:
                        error = exc
            if mounted_staging:
                try:
                    self.run(["umount", str(staging)])
                except Exception as exc:
                    if error is None:
                        error = exc
            if error is not None and not body_failed:
                raise error

    def command_line(self, device: VerityDevice, recovery: VerityDevice | None,
                     role: str, extra: str) -> str:
        if role not in {"normal", "recovery"}:
            raise VerifiedBootError("unknown UKI role")
        if re.search(r"(?:^|\s)(?:root|rootflags|rootfstype|kibaos_boot|kibaos_root_|kibaos_recovery_)\S*=", extra):
            raise VerifiedBootError("extra kernel options cannot replace verified boot metadata")
        selected = recovery if role == "recovery" else device
        if selected is None:
            raise VerifiedBootError("recovery verity metadata is required")
        fields = [
            f"root=/dev/mapper/{selected.name}", "ro", "rootflags=subvol=@", "rootfstype=btrfs",
            f"kibaos_boot={role}", f"kibaos_root_data={selected.data_spec}",
            f"kibaos_root_hash={selected.hash_spec}", f"kibaos_root_roothash={selected.root_hash}",
            f"kibaos_root_salt={selected.salt}",
        ]
        if role == "normal":
            fields += [
                f"kibaos_recovery_data={recovery.data_spec}",
                f"kibaos_recovery_hash={recovery.hash_spec}",
                f"kibaos_recovery_roothash={recovery.root_hash}",
                f"kibaos_recovery_salt={recovery.salt}",
            ]
        if role == "recovery":
            fields.append("kibaos.installer=recovery")
        if extra.strip():
            fields.append(extra.strip())
        return " ".join(fields)

    def build_uki(self, device: VerityDevice, recovery: VerityDevice | None, role: str,
                  kernel: Path, initrd: Path, microcode: Path | None, os_release: Path,
                  key: Path, cert: Path, output: Path, extra: str) -> str:
        output.parent.mkdir(parents=True, exist_ok=True)
        command = ["ukify", "build", "--linux", str(kernel)]
        if microcode is not None:
            command += ["--microcode", str(microcode)]
        command += [
            "--initrd", str(initrd), "--cmdline", self.command_line(device, recovery, role, extra),
            "--os-release", str(os_release), "--secureboot-private-key", str(key),
            "--secureboot-certificate", str(cert), "--signtool", "sbsign", "--output", str(output),
        ]
        self.run(command)
        self.run(["sbverify", "--cert", str(cert), str(output)])
        return hashlib.sha256(output.read_bytes()).hexdigest()

    @staticmethod
    def remove_boot_entries(esp: Path) -> None:
        entries = esp / "loader/entries"
        if entries.is_symlink() or entries.is_file():
            entries.unlink()
        elif entries.exists():
            shutil.rmtree(entries)

    def write_boot_configuration(self, esp: Path, normal_uki: Path, recovery_uki: Path,
                                 enroll: str) -> None:
        entries = esp / "loader/entries"
        self.remove_boot_entries(esp)
        entries.mkdir(parents=True)
        (entries / "kibaos.conf").write_text(
            f"title KibaOS\nefi /loader/uki/{normal_uki.name}\n", encoding="utf-8"
        )
        (entries / "kibaos-recovery.conf").write_text(
            f"title KibaOS Recovery\nefi /loader/uki/{recovery_uki.name}\n", encoding="utf-8"
        )
        loader = f"default kibaos.conf\nconsole-mode max\neditor no\n"
        if enroll != "none":
            loader += f"secure-boot-enroll {enroll}\n"
        (esp / "loader/loader.conf").write_text(loader, encoding="utf-8")

    def install(self, *, root_data: str, root_hash_device: str, recovery_data: str,
                recovery_hash_device: str, esp_device: str, esp_mount: Path, live_root: Path,
                key: Path, cert: Path, work: Path, extra_cmdline: str = "",
                secure_boot_enroll: str = "none") -> dict[str, str]:
        if secure_boot_enroll not in {"none", "manual", "if-safe"}:
            raise VerifiedBootError("invalid Secure Boot enrollment mode")
        work.mkdir(parents=True, exist_ok=True)
        esp_mount.mkdir(parents=True, exist_ok=True)
        mounted_esp = False
        error = None
        try:
            self.run(["mount", str(esp_device), str(esp_mount)])
            mounted_esp = True
            kernel = esp_mount / "vmlinuz-linux"
            initrd = esp_mount / "initramfs-linux.img"
            if not kernel.is_file() or not initrd.is_file():
                raise VerifiedBootError("the ESP does not contain the kernel and initramfs")
            microcode = None
            for candidate in (esp_mount / "intel-ucode.img", esp_mount / "amd-ucode.img"):
                if candidate.is_file():
                    microcode = candidate
                    break
            os_release = live_root / "etc/os-release"
            if not os_release.is_file():
                os_release = live_root / "usr/lib/os-release"
            if not os_release.is_file():
                raise VerifiedBootError("the live root has no os-release")
            root_device = self.format_verity("kibaos-root", root_data, root_hash_device, work)
            self.check_read_only(root_device, work)
            self.prepare_recovery(recovery_data, live_root, work)
            recovery_device = self.format_verity("kibaos-recovery", recovery_data, recovery_hash_device, work)
            self.check_read_only(recovery_device, work)
            normal_uki = esp_mount / "loader/uki/kibaos.efi"
            recovery_uki = esp_mount / "loader/uki/kibaos-recovery.efi"
            normal_digest = self.build_uki(
                root_device, recovery_device, "normal", kernel, initrd, microcode,
                os_release, key, cert, normal_uki, extra_cmdline,
            )
            recovery_digest = self.build_uki(
                root_device, recovery_device, "recovery", kernel, initrd, microcode,
                os_release, key, cert, recovery_uki, extra_cmdline,
            )
            self.write_boot_configuration(esp_mount, normal_uki, recovery_uki, secure_boot_enroll)
            report = {
                "schema": 1,
                "root": {
                    "name": root_device.name, "data": root_device.data_spec,
                    "hash": root_device.hash_spec, "root_hash": root_device.root_hash,
                },
                "recovery": {
                    "name": recovery_device.name, "data": recovery_device.data_spec,
                    "hash": recovery_device.hash_spec, "root_hash": recovery_device.root_hash,
                },
                "uki": {"normal_sha256": normal_digest, "recovery_sha256": recovery_digest},
            }
            report_path = esp_mount / "loader/uki/verified-boot.json"
            report_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            return report
        except Exception as exc:
            error = exc
            if mounted_esp:
                self.remove_boot_entries(esp_mount)
                (esp_mount / "loader/loader.conf").write_text("editor no\n", encoding="utf-8")
            raise
        finally:
            body_failed = error is not None
            if mounted_esp:
                try:
                    self.run(["umount", str(esp_mount)])
                except Exception as exc:
                    if error is None:
                        error = exc
            if error is not None and not body_failed:
                raise error


def main() -> int:
    import argparse

    parser = argparse.ArgumentParser(prog="kibaos-verified-boot")
    parser.add_argument("--root-data", required=True)
    parser.add_argument("--root-hash-device", required=True)
    parser.add_argument("--recovery-data", required=True)
    parser.add_argument("--recovery-hash-device", required=True)
    parser.add_argument("--esp-device", required=True)
    parser.add_argument("--esp-mount", required=True, type=Path)
    parser.add_argument("--live-root", required=True, type=Path)
    parser.add_argument("--key", required=True, type=Path)
    parser.add_argument("--cert", required=True, type=Path)
    parser.add_argument("--work", required=True, type=Path)
    parser.add_argument("--extra-cmdline", default="")
    parser.add_argument("--secure-boot-enroll", default="none", choices=("none", "manual", "if-safe"))
    args = parser.parse_args()
    try:
        report = VerifiedBoot().install(
            root_data=args.root_data, root_hash_device=args.root_hash_device,
            recovery_data=args.recovery_data, recovery_hash_device=args.recovery_hash_device,
            esp_device=args.esp_device, esp_mount=args.esp_mount, live_root=args.live_root,
            key=args.key, cert=args.cert, work=args.work, extra_cmdline=args.extra_cmdline,
            secure_boot_enroll=args.secure_boot_enroll,
        )
    except (VerifiedBootError, OSError) as exc:
        parser.exit(1, f"kibaos-verified-boot: {exc}\n")
    print(json.dumps(report, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
