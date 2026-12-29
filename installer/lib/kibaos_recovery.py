from __future__ import annotations

import contextlib
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath

ESP_TYPE_GUID = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
SUPPORTED_FILESYSTEMS = {"btrfs", "ext4", "xfs"}
BOOT_RECORD_FORMAT = "kibaos-boot-record"
BOOT_RECORD_VERSION = 1
RELEASE_FINGERPRINT = "048C8D8F72232DA8EB9021826F3ADAA910402491"
DEFAULT_RELEASE_BASE = "https://sourceforge.net/projects/kibaos/files/x86_64"


class RecoveryError(RuntimeError):
    pass


@dataclass(frozen=True)
class Target:
    path: str
    name: str
    fstype: str
    size: int = 0
    model: str = ""
    mountpoints: tuple[str, ...] = ()
    parttype: str = ""
    uuid: str = ""
    pkname: str = ""

    @property
    def identity(self) -> str:
        return self.uuid or self.path

    @property
    def label(self) -> str:
        size = f"{self.size / (1024 ** 3):.1f} GiB" if self.size else "unknown size"
        model = f" {self.model}" if self.model else ""
        return f"{self.path}{model}, {self.fstype}, {size}"


@dataclass
class MountedTarget:
    root: Path
    mounts: list[tuple[str, Path]]


@dataclass(frozen=True)
class VerifiedImage:
    path: Path
    name: str
    sha256: str
    work_root: Path


def _unescape_mount(value: str) -> str:
    return value.replace("\\040", " ").replace("\\011", "\t").replace("\\012", "\n").replace("\\134", "\\")


def _safe_relative(value: str) -> PurePosixPath:
    path = PurePosixPath(value)
    if path.is_absolute() or not path.parts or ".." in path.parts:
        raise RecoveryError(f"Unsafe recovery path: {value}")
    return path


def _format_error(argv: list[str], result: subprocess.CompletedProcess) -> str:
    detail = (result.stderr or result.stdout or "").strip()
    if len(detail) > 1200:
        detail = detail[-1200:]
    return f"{Path(argv[0]).name} failed" + (f": {detail}" if detail else "")


class RecoveryBackend:
    def __init__(
        self,
        *,
        mount_table: str = "/proc/mounts",
        work_root: str = "/run/kibaos-internet-recovery",
        runner=None,
        now=None,
    ) -> None:
        self.mount_table = mount_table
        self.work_root = Path(work_root)
        self.runner = runner or self._subprocess_runner
        self.now = now or (lambda: datetime.now(timezone.utc))
        self._devices: list[dict] = []

    @staticmethod
    def _subprocess_runner(argv: list[str], input_text: str | None = None):
        return subprocess.run(
            argv,
            input=input_text,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )

    def _call(self, argv: list[str], input_text: str | None = None):
        try:
            return self.runner(argv, input_text)
        except (OSError, subprocess.SubprocessError) as exc:
            raise RecoveryError(f"Could not run {Path(argv[0]).name}: {exc}") from exc

    def _output(self, argv: list[str]) -> str:
        result = self._call(argv)
        if result.returncode != 0:
            raise RecoveryError(_format_error(argv, result))
        return result.stdout or ""

    def _mounts(self) -> list[tuple[str, str]]:
        try:
            lines = Path(self.mount_table).read_text(encoding="utf-8").splitlines()
        except OSError:
            return []
        mounts = []
        for line in lines:
            fields = line.split()
            if len(fields) < 2:
                continue
            mounts.append((_unescape_mount(fields[0]), _unescape_mount(fields[1])))
        return mounts

    @staticmethod
    def _flatten_devices(nodes: list[dict], parent: str = "") -> list[dict]:
        flattened = []
        for node in nodes:
            item = dict(node)
            name = str(item.get("name") or "")
            item["pkname"] = str(item.get("pkname") or parent)
            item["path"] = str(item.get("path") or (f"/dev/{name}" if name else ""))
            flattened.append(item)
            flattened.extend(RecoveryBackend._flatten_devices(item.get("children") or [], name))
        return flattened

    def _read_devices(self) -> list[dict]:
        fields = "NAME,PATH,TYPE,FSTYPE,SIZE,MODEL,MOUNTPOINT,PARTTYPE,UUID,PKNAME"
        output = self._output(["lsblk", "--json", "--bytes", "--output", fields])
        try:
            payload = json.loads(output)
            nodes = payload["blockdevices"]
        except (ValueError, KeyError, TypeError) as exc:
            raise RecoveryError("Could not read the disk list") from exc
        self._devices = self._flatten_devices(nodes)
        return self._devices

    @staticmethod
    def _node_target(node: dict, mounts: list[tuple[str, str]]) -> Target:
        path = str(node.get("path") or "")
        mountpoints = {str(node.get("mountpoint") or "")}
        mountpoints.update(target for source, target in mounts if source == path)
        try:
            size = int(node.get("size") or 0)
        except (TypeError, ValueError):
            size = 0
        return Target(
            path=path,
            name=str(node.get("name") or Path(path).name),
            fstype=str(node.get("fstype") or ""),
            size=size,
            model=str(node.get("model") or "").strip(),
            mountpoints=tuple(sorted(item for item in mountpoints if item)),
            parttype=str(node.get("parttype") or ""),
            uuid=str(node.get("uuid") or ""),
            pkname=str(node.get("pkname") or ""),
        )

    def list_targets(self) -> list[Target]:
        devices = self._read_devices()
        mounts = self._mounts()
        targets = []
        for node in devices:
            if node.get("type") in {"loop", "rom", "zram"}:
                continue
            fstype = str(node.get("fstype") or "")
            if fstype not in SUPPORTED_FILESYSTEMS:
                continue
            target = self._node_target(node, mounts)
            if not target.path.startswith("/dev/") or target.mountpoints:
                continue
            targets.append(target)
        return targets

    def select_target(self, path: str) -> Target:
        if not path.startswith("/dev/") or path.startswith("/dev/loop"):
            raise RecoveryError("Choose a disk partition, not the recovery medium")
        for target in self.list_targets():
            if target.path == path:
                return target
        raise RecoveryError("That disk is mounted, encrypted, or is not a supported KibaOS filesystem")

    def disk_for_target(self, target_path: str) -> Target:
        target = self.select_target(target_path)
        if target.pkname:
            disk_path = f"/dev/{target.pkname}"
        else:
            disk_path = target.path
        for node in self._read_devices():
            if node.get("path") == disk_path and node.get("type") == "disk":
                return self._node_target(node, self._mounts())
        raise RecoveryError("Could not identify the whole disk for the selected installation")

    def _require_confirmation(self, supplied: str, expected: str) -> None:
        if supplied != expected:
            raise RecoveryError("Confirmation did not match the selected recovery action")

    def _ensure_unmounted(self, target: Target) -> None:
        if not Path(self.mount_table).is_file():
            raise RecoveryError("Cannot verify that the selected disk is unmounted")
        mounts = self._mounts()
        if any(source == target.path for source, _ in mounts):
            raise RecoveryError(f"Unmount {target.path} before changing it")
        for mounted in getattr(self, "_active_mounts", []):
            if mounted[0] == target.path:
                raise RecoveryError(f"{target.path} is still mounted")

    def _looks_like_root(self, root: Path) -> bool:
        return (root / "etc/os-release").exists() and (
            (root / "etc/pacman.conf").exists() or (root / "boot/loader/entries").is_dir()
        )

    def _mount_options(self, target: Target, write: bool) -> list[list[str]]:
        access = "rw" if write else "ro"
        if target.fstype == "btrfs":
            return [[access, "subvol=@"], [access]]
        return [[access]]

    def _mount_one(self, source: str, destination: Path, options: list[str]) -> bool:
        result = self._call(["mount", "-o", ",".join(options), source, str(destination)])
        return result.returncode == 0

    def mount_target(self, target: Target, *, write: bool = False, with_esp: bool = False) -> MountedTarget:
        self._ensure_unmounted(target)
        if target.fstype not in SUPPORTED_FILESYSTEMS:
            raise RecoveryError(f"Unsupported filesystem: {target.fstype}")
        esp = self.find_esp(target) if with_esp else None
        if with_esp and esp is None:
            raise RecoveryError("No EFI system partition was found for this installation")
        if esp is not None and esp.mountpoints:
            raise RecoveryError("The EFI system partition is already mounted")
        self.work_root.mkdir(parents=True, exist_ok=True, mode=0o700)
        root = self.work_root / "target"
        if root.exists() and any(str(root) == mount for _, mount in self._mounts()):
            raise RecoveryError("The recovery mount point is already in use")
        root.mkdir(parents=True, exist_ok=True)
        mounts: list[tuple[str, Path]] = []
        for options in self._mount_options(target, write):
            if not self._mount_one(target.path, root, options):
                continue
            if not self._looks_like_root(root):
                unmounted = self._call(["umount", str(root)])
                if unmounted.returncode != 0:
                    raise RecoveryError(_format_error(["umount"], unmounted))
                continue
            mounts.append((target.path, root))
            if esp is not None:
                boot = root / "boot"
                boot.mkdir(parents=True, exist_ok=True)
                access = "rw" if write else "ro"
                if not self._mount_one(esp.path, boot, [access]):
                    unmounted = self._call(["umount", str(root)])
                    if unmounted.returncode != 0:
                        raise RecoveryError(
                            "Could not mount the EFI system partition and could not unmount the target: "
                            + _format_error(["umount"], unmounted)
                        )
                    raise RecoveryError("Could not mount the EFI system partition")
                mounts.append((esp.path, boot))
            return MountedTarget(root=root, mounts=mounts)
        raise RecoveryError(
            f"Could not mount {target.path}. Unlock encrypted disks before starting recovery."
        )

    def unmount_target(self, mounted: MountedTarget) -> None:
        for _source, path in reversed(mounted.mounts):
            result = self._call(["umount", str(path)])
            if result.returncode != 0:
                raise RecoveryError(
                    f"Could not unmount {path}; remaining recovery mounts were left in place: "
                    + _format_error(["umount"], result)
                )

    def mounted_target(self, target: Target, *, write: bool = False, with_esp: bool = False):
        backend = self

        class MountContext:
            def __enter__(self) -> Path:
                self.mounted = backend.mount_target(target, write=write, with_esp=with_esp)
                return self.mounted.root

            def __exit__(self, exc_type, exc, traceback) -> bool:
                backend.unmount_target(self.mounted)
                return False

        return MountContext()

    def find_esp(self, target: Target) -> Target | None:
        devices = self._read_devices()
        candidates = []
        for node in devices:
            if node.get("type") != "part" or node.get("pkname") != target.pkname:
                continue
            parttype = str(node.get("parttype") or "").upper()
            fstype = str(node.get("fstype") or "")
            if parttype == ESP_TYPE_GUID or fstype == "vfat":
                candidates.append(self._node_target(node, self._mounts()))
        if not candidates:
            return None
        typed = [item for item in candidates if item.parttype.upper() == ESP_TYPE_GUID]
        if len(typed) == 1:
            return typed[0]
        if len(candidates) == 1:
            return candidates[0]
        raise RecoveryError("More than one EFI system partition was found; recovery needs a clear target")

    def repair_filesystem(self, target_path: str, confirmation: str) -> str:
        target = self.select_target(target_path)
        self._require_confirmation(confirmation, f"REPAIR:{target.path}")
        self._ensure_unmounted(target)
        commands = {
            "btrfs": ["btrfs", "check", "--repair", target.path],
            "ext4": ["e2fsck", "-fy", target.path],
            "xfs": ["xfs_repair", target.path],
        }
        result = self._call(commands[target.fstype])
        accepted = {0}
        if target.fstype == "ext4":
            accepted.add(1)
        if result.returncode not in accepted:
            raise RecoveryError(_format_error(commands[target.fstype], result))
        return f"Filesystem check finished for {target.path}."

    def reinstall_desktop(self, target_path: str, confirmation: str) -> str:
        target = self.select_target(target_path)
        self._require_confirmation(confirmation, f"REINSTALL:{target.path}")
        with self.mounted_target(target, write=True) as root:
            if not (root / "etc/pacman.conf").is_file():
                raise RecoveryError("The selected target has no pacman configuration")
            result = self._call([
                "arch-chroot", str(root), "pacman", "-S", "--noconfirm", "chromiumos-ash"
            ])
            if result.returncode != 0:
                raise RecoveryError(_format_error(["pacman"], result))
        return f"Reinstalled chromiumos-ash on {target.path}."

    def _download_file(self, url: str, destination: Path) -> None:
        result = self._call([
            "curl", "--fail", "--location", "--silent", "--show-error",
            "--output", str(destination), "--", url,
        ])
        if result.returncode != 0:
            raise RecoveryError(_format_error(["curl"], result))

    def _verify_release_signature(self, keyring: Path, signature: Path, data: Path) -> None:
        result = self._call([
            "gpgv", "--status-fd", "1", "--keyring", str(keyring),
            str(signature), str(data),
        ])
        valid = any(
            line.startswith("[GNUPG:] VALIDSIG ")
            and len(line.split()) > 2
            and line.split()[2].upper() == RELEASE_FINGERPRINT
            for line in (result.stdout or "").splitlines()
        )
        if result.returncode != 0 or not valid:
            raise RecoveryError("Release signature verification failed")

    @staticmethod
    def _release_keyring() -> Path:
        configured = os.environ.get("KIBAOS_RECOVERY_RELEASE_KEY", "")
        candidates = [
            configured,
            "/usr/local/share/kibaos/kibaos-release.gpg",
            "/opt/kibaos/repo/kibaos-repository.gpg",
            str(Path(__file__).resolve().parents[2] / "pins/kibaos-release.gpg"),
        ]
        for candidate in candidates:
            if candidate and Path(candidate).is_file():
                return Path(candidate)
        raise RecoveryError("The pinned KibaOS release public key is missing")

    def download_and_verify_image(
        self, *, build: str | int | None = None, base_url: str | None = None,
        progress=None,
    ) -> VerifiedImage:
        base_url = (
            base_url or os.environ.get("KIBAOS_RECOVERY_RELEASE_BASE")
            or DEFAULT_RELEASE_BASE
        ).rstrip("/")
        if not re.fullmatch(r"https://[^\s]+", base_url):
            raise RecoveryError("The release mirror must use HTTPS")
        self.work_root.mkdir(parents=True, exist_ok=True, mode=0o700)
        work = Path(tempfile.mkdtemp(prefix="release-", dir=self.work_root))
        try:
            keyring = self._release_keyring()
            if build is None:
                metadata = work / "last-iso-build-number-x86_64.txt"
                self._download_file(
                    f"{base_url}/last-iso-build-number-x86_64.txt/download", metadata
                )
                build = metadata.read_text(encoding="utf-8").strip()
            build = str(build)
            if not re.fullmatch(r"[0-9]+", build):
                raise RecoveryError("The release build number is invalid")
            name = f"kibaos-v{build}.iso"

            def fetch(filename: str) -> Path:
                destination = work / filename
                self._download_file(f"{base_url}/{filename}/download", destination)
                return destination

            if progress:
                progress(f"Downloading {name} verification data")
            checksum = fetch(f"{name}.sha256")
            checksum_signature = fetch(f"{name}.sha256.sig")
            iso_signature = fetch(f"{name}.sig")
            self._verify_release_signature(keyring, checksum_signature, checksum)
            lines = [line for line in checksum.read_text(encoding="utf-8").splitlines() if line.strip()]
            if len(lines) != 1:
                raise RecoveryError("The release checksum must contain exactly one record")
            fields = lines[0].split()
            if (
                len(fields) != 2
                or not re.fullmatch(r"[0-9a-fA-F]{64}", fields[0])
                or fields[1].lstrip("*") != name
            ):
                raise RecoveryError("The release checksum does not match the selected ISO")
            expected_digest = fields[0].lower()
            iso_path = work / name
            if progress:
                progress(f"Downloading {name}")
            self._download_file(f"{base_url}/{name}/download", iso_path)
            digest = hashlib.sha256()
            with iso_path.open("rb") as handle:
                for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                    digest.update(chunk)
            actual_digest = digest.hexdigest()
            if actual_digest != expected_digest:
                raise RecoveryError("The downloaded ISO checksum does not match")
            if progress:
                progress("Verifying the ISO signature")
            self._verify_release_signature(keyring, iso_signature, iso_path)
            return VerifiedImage(iso_path, name, actual_digest, work)
        except Exception:
            shutil.rmtree(work, ignore_errors=True)
            raise

    def _mount_read_only(self, source: Path, destination: Path) -> None:
        result = self._call([
            "mount", "-o", "loop,ro", str(source), str(destination),
        ])
        if result.returncode != 0:
            raise RecoveryError(_format_error(["mount"], result))

    @contextlib.contextmanager
    def mounted_verified_image(self, image: VerifiedImage):
        iso_mount = image.work_root / "iso-mount"
        root_mount = image.work_root / "root-mount"
        iso_mount.mkdir(mode=0o700, exist_ok=True)
        root_mount.mkdir(mode=0o700, exist_ok=True)
        mounted: list[Path] = []
        error = None
        try:
            self._mount_read_only(image.path, iso_mount)
            mounted.append(iso_mount)
            candidates = [
                iso_mount / "arch/boot/x86_64/airootfs.sfs",
                iso_mount / "arch/boot/x86_64/airootfs.erofs",
                iso_mount / "airootfs.sfs",
            ]
            squashfs = next((path for path in candidates if path.is_file()), None)
            if squashfs is None:
                raise RecoveryError("The verified ISO does not contain a KibaOS live root")
            self._mount_read_only(squashfs, root_mount)
            mounted.append(root_mount)
            if not (root_mount / "etc/os-release").is_file() or not (root_mount / "usr").is_dir():
                raise RecoveryError("The verified ISO live root is incomplete")
            yield root_mount
        except Exception as exc:
            error = exc
            raise
        finally:
            unmount_error = None
            for path in reversed(mounted):
                result = self._call(["umount", str(path)])
                if result.returncode != 0 and unmount_error is None:
                    unmount_error = RecoveryError(_format_error(["umount"], result))
            if unmount_error is not None and error is None:
                raise unmount_error

    @staticmethod
    def installer_environment(root: Path) -> dict[str, str]:
        root = Path(root)
        environment = {
            "KIBAOS_LIVE_ROOTFS": str(root),
            "KIBAOS_BOOT_SCREEN_ROOT": str(root),
            "KIBAOS_BUNDLE_DIR": str(root / "opt/kibaos/repo"),
            "KIBAOS_REPO_KEY_FILE": str(root / "opt/kibaos/repo/kibaos-repository.gpg"),
            "KIBAOS_REPO_FINGERPRINT_FILE": str(root / "etc/kibaos-installer/repo-fingerprint"),
        }
        key = root / "etc/kibaos/secure-boot/db.key"
        certificate = root / "etc/kibaos/secure-boot/db.pem"
        if key.is_file() and certificate.is_file():
            environment["KIBAOS_SECURE_BOOT_KEY"] = str(key)
            environment["KIBAOS_SECURE_BOOT_CERT"] = str(certificate)
        return environment

    @staticmethod
    def _copy_tree(source: Path, destination: Path) -> None:
        destination.mkdir(parents=True, exist_ok=False)
        for entry in source.iterdir():
            output = destination / entry.name
            if entry.is_symlink():
                raise RecoveryError(f"Boot-record links are not supported: {entry}")
            if entry.is_dir():
                RecoveryBackend._copy_tree(entry, output)
            elif entry.is_file():
                shutil.copy2(entry, output)
            else:
                raise RecoveryError(f"Unsupported boot-record entry: {entry}")

    @staticmethod
    def _hash_file(path: Path) -> str:
        digest = hashlib.sha256()
        with path.open("rb") as handle:
            for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                digest.update(chunk)
        return digest.hexdigest()

    @staticmethod
    def _boot_artifacts(boot: Path) -> list[Path]:
        artifacts = []
        entries = boot / "loader/entries"
        if not entries.is_dir():
            return artifacts
        for entry in entries.glob("*.conf"):
            for line in entry.read_text(encoding="utf-8", errors="replace").splitlines():
                fields = line.split()
                if len(fields) != 2 or fields[0] not in {"linux", "initrd"}:
                    continue
                relative = _safe_relative(fields[1].lstrip("/"))
                artifact = boot.joinpath(*relative.parts)
                if artifact.is_symlink() or not artifact.is_file():
                    raise RecoveryError(f"Boot entry names a missing or linked file: {fields[1]}")
                artifacts.append(artifact)
        return artifacts

    @staticmethod
    def _default_entry(boot: Path) -> str:
        loader_conf = boot / "loader/loader.conf"
        if not loader_conf.is_file():
            return ""
        for line in loader_conf.read_text(encoding="utf-8", errors="replace").splitlines():
            fields = line.split()
            if len(fields) == 2 and fields[0] == "default":
                name = fields[1]
                if name.endswith(".conf") and "/" not in name and ".." not in name:
                    return name
        return ""

    def _validate_destination(self, destination: str) -> Path:
        path = Path(destination).expanduser()
        if not path.is_absolute():
            path = Path.cwd() / path
        path = path.resolve()
        if path == Path("/"):
            raise RecoveryError("Choose a persistent folder outside the recovery medium")
        protected = ["/dev", "/proc", "/sys", "/run/archiso", "/run/kibaos-internet-recovery", "/tmp"]
        for item in protected:
            if path == Path(item) or Path(item) in path.parents:
                raise RecoveryError("Choose a persistent folder outside the recovery medium")
        if not path.is_dir():
            raise RecoveryError("The backup folder does not exist")
        if not os.access(path, os.W_OK):
            raise RecoveryError("The backup folder is not writable")
        try:
            lines = Path(self.mount_table).read_text(encoding="utf-8").splitlines()
        except OSError as exc:
            raise RecoveryError("Cannot verify the backup folder filesystem") from exc
        candidates = []
        volatile = {
            "overlay", "tmpfs", "rootfs", "squashfs", "ramfs", "devtmpfs",
            "proc", "sysfs", "cgroup", "cgroup2", "efivarfs", "debugfs",
            "tracefs", "securityfs", "pstore", "bpf", "binfmt_misc", "autofs", "none",
        }
        for line in lines:
            fields = line.split()
            if len(fields) < 3:
                continue
            mountpoint = Path(_unescape_mount(fields[1]))
            if path == mountpoint or mountpoint in path.parents:
                candidates.append((len(mountpoint.parts), fields[2]))
        if not candidates:
            raise RecoveryError("Cannot verify the backup folder filesystem")
        filesystem = max(candidates, key=lambda item: item[0])[1]
        if filesystem in volatile:
            raise RecoveryError("Choose a persistent folder outside the recovery medium")
        return path

    def backup_boot_record(self, target_path: str, destination: str, confirmation: str) -> str:
        target = self.select_target(target_path)
        destination_path = self._validate_destination(destination)
        self._require_confirmation(confirmation, f"BACKUP:{target.path}:{destination_path}")
        with self.mounted_target(target, write=False, with_esp=True) as root:
            boot = root / "boot"
            if boot.is_symlink() or not boot.is_dir():
                raise RecoveryError("The target boot directory is not a safe directory")
            loader = boot / "loader"
            if loader.is_symlink() or not loader.is_dir():
                raise RecoveryError("The selected target has no systemd-boot record")
            if (boot / "EFI").is_symlink():
                raise RecoveryError("The target EFI directory is linked")
            if not any((loader / "entries").glob("*.conf")):
                raise RecoveryError("The selected target has no boot entries to back up")
            default_entry = self._default_entry(boot)
            if default_entry and not (loader / "entries" / default_entry).is_file():
                raise RecoveryError("The default boot entry is missing from the target")
            self._boot_artifacts(boot)
            stamp = self.now().strftime("%Y%m%dT%H%M%SZ")
            final = destination_path / f"boot-record-{stamp}"
            suffix = 1
            while final.exists():
                final = destination_path / f"boot-record-{stamp}-{suffix}"
                suffix += 1
            temporary = Path(tempfile.mkdtemp(prefix=".boot-record-", dir=destination_path))
            try:
                self._copy_tree(loader, temporary / "loader")
                efi = boot / "EFI"
                if efi.is_dir():
                    self._copy_tree(efi, temporary / "EFI")
                files = []
                for path in sorted(temporary.rglob("*")):
                    if path.is_file() and not path.is_symlink():
                        files.append({
                            "path": path.relative_to(temporary).as_posix(),
                            "sha256": self._hash_file(path),
                        })
                manifest = {
                    "format": BOOT_RECORD_FORMAT,
                    "version": BOOT_RECORD_VERSION,
                    "target_id": target.identity,
                    "target_path": target.path,
                    "created": self.now().isoformat(),
                    "default_entry": default_entry,
                    "files": files,
                }
                (temporary / "manifest.json").write_text(
                    json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
                )
                result = self._call(["efibootmgr", "-v"])
                if result.returncode == 0:
                    (temporary / "efibootmgr.txt").write_text(result.stdout or "", encoding="utf-8")
                temporary.rename(final)
            except Exception:
                shutil.rmtree(temporary, ignore_errors=True)
                raise
        return str(final)

    def _read_backup(self, backup: str, target: Target) -> tuple[Path, dict]:
        path = Path(backup).expanduser().resolve()
        manifest_path = path / "manifest.json"
        if not path.is_dir() or not manifest_path.is_file() or manifest_path.is_symlink():
            raise RecoveryError("Choose a boot-record backup folder")
        try:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            raise RecoveryError("The boot-record backup is not readable") from exc
        if not isinstance(manifest, dict):
            raise RecoveryError("The boot-record backup has an invalid manifest")
        if manifest.get("format") != BOOT_RECORD_FORMAT or manifest.get("version") != BOOT_RECORD_VERSION:
            raise RecoveryError("This is not a supported KibaOS boot-record backup")
        if manifest.get("target_id") != target.identity:
            raise RecoveryError("This backup belongs to a different disk")
        if not isinstance(manifest.get("files"), list):
            raise RecoveryError("The boot-record backup has no file manifest")
        listed = set()
        for item in manifest["files"]:
            if not isinstance(item, dict) or not isinstance(item.get("path"), str):
                raise RecoveryError("The boot-record backup has an invalid file manifest")
            relative = _safe_relative(item["path"])
            if relative.parts[0] not in {"loader", "EFI"}:
                raise RecoveryError("The backup contains an unexpected path")
            if relative.as_posix() in listed:
                raise RecoveryError("The backup contains a duplicate manifest entry")
            listed.add(relative.as_posix())
            source = path
            for part in relative.parts:
                source = source / part
                if source.is_symlink():
                    raise RecoveryError("The boot-record backup contains a linked path")
            if not source.is_file():
                raise RecoveryError("The boot-record backup contains an unsafe file")
            if item.get("sha256") and self._hash_file(source) != item["sha256"]:
                raise RecoveryError(f"Boot-record backup checksum failed: {relative}")
        for name in ("loader", "EFI"):
            directory = path / name
            if not directory.exists():
                continue
            if directory.is_symlink() or not directory.is_dir():
                raise RecoveryError("The boot-record backup contains an unsafe directory")
            for current, directories, files in os.walk(directory, followlinks=False):
                for entry in directories + files:
                    if (Path(current) / entry).is_symlink():
                        raise RecoveryError("The boot-record backup contains a linked path")
                for entry in files:
                    source = Path(current) / entry
                    relative = source.relative_to(path).as_posix()
                    if relative not in listed:
                        raise RecoveryError(f"Boot-record backup contains an unlisted file: {relative}")
        entries = path / "loader/entries"
        if not entries.is_dir() or not any(entries.glob("*.conf")):
            raise RecoveryError("The backup has no boot entries")
        default = manifest.get("default_entry", "")
        if not isinstance(default, str):
            raise RecoveryError("The backup has an invalid default boot entry")
        if default and (not default.endswith(".conf") or "/" in default or ".." in default):
            raise RecoveryError("The backup has an invalid default boot entry")
        if default and not (path / "loader/entries" / default).is_file():
            raise RecoveryError("The backup default boot entry is missing")
        return path, manifest

    @staticmethod
    def _remove_path(path: Path) -> None:
        if path.is_symlink() or path.is_file():
            path.unlink()
        elif path.exists():
            shutil.rmtree(path)

    def _swap_boot_directory(self, source: Path, destination: Path) -> tuple[Path, Path]:
        staging = destination.parent / f".kibaos-restore-{destination.name}.new"
        previous = destination.parent / f".kibaos-restore-{destination.name}.old"
        self._remove_path(staging)
        self._remove_path(previous)
        self._copy_tree(source, staging)
        had_previous = destination.exists() or destination.is_symlink()
        if had_previous:
            destination.rename(previous)
        try:
            staging.rename(destination)
        except Exception:
            if had_previous and previous.exists():
                previous.rename(destination)
            raise
        return previous, destination

    def restore_boot_record(self, target_path: str, backup: str, confirmation: str) -> str:
        target = self.select_target(target_path)
        backup_path, _manifest = self._read_backup(backup, target)
        self._require_confirmation(confirmation, f"RESTORE:{target.path}:{backup_path}")
        with self.mounted_target(target, write=True, with_esp=True) as root:
            boot = root / "boot"
            if boot.is_symlink() or not boot.is_dir():
                raise RecoveryError("The target boot directory is not a safe directory")
            saved_loader = backup_path / "loader"
            if not saved_loader.is_dir():
                raise RecoveryError("The backup has no boot loader record")
            saved_entries = saved_loader / "entries"
            if not saved_entries.is_dir() or not any(saved_entries.glob("*.conf")):
                raise RecoveryError("The backup has no boot entries")
            for entry in saved_entries.glob("*.conf"):
                for line in entry.read_text(encoding="utf-8", errors="replace").splitlines():
                    fields = line.split()
                    if len(fields) == 2 and fields[0] in {"linux", "initrd"}:
                        relative = _safe_relative(fields[1].lstrip("/"))
                        artifact = boot.joinpath(*relative.parts)
                        if artifact.is_symlink() or not artifact.is_file():
                            raise RecoveryError(
                                f"The current system does not have {fields[1]}; restore was stopped"
                            )
            swapped = []
            try:
                for name in ("loader", "EFI"):
                    source = backup_path / name
                    if not source.is_dir():
                        continue
                    destination = boot / name
                    if destination.is_symlink():
                        raise RecoveryError(f"Refusing to replace linked boot directory: {destination}")
                    previous, current = self._swap_boot_directory(source, destination)
                    swapped.append((previous, current))
            except Exception:
                for previous, current in reversed(swapped):
                    self._remove_path(current)
                    if previous.exists():
                        previous.rename(current)
                raise
            for previous, _ in swapped:
                self._remove_path(previous)
        return f"Restored the boot record from {backup_path}."

    def network_status(self) -> dict:
        result = self._call(["nmcli", "-t", "-f", "STATE,CONNECTIVITY", "general"])
        if result.returncode != 0:
            return {"available": False, "connected": False, "summary": "NetworkManager is unavailable"}
        fields = (result.stdout or "").strip().split(":")
        state = fields[0] if fields else ""
        connectivity = fields[1] if len(fields) > 1 else ""
        connected = state == "connected" and connectivity == "full"
        summary = "Internet connected" if connected else "No internet connection"
        return {"available": True, "connected": connected, "summary": summary}

    def connect_wifi(self, ssid: str, password: str) -> dict:
        ssid = ssid.strip()
        if not ssid or "\n" in ssid or "\r" in ssid:
            raise RecoveryError("Enter a Wi-Fi network name")
        if "\n" in password or "\r" in password:
            raise RecoveryError("The Wi-Fi password contains an invalid character")
        result = self._call(
            ["nmcli", "--ask", "device", "wifi", "connect", ssid],
            password + "\n",
        )
        if result.returncode != 0:
            raise RecoveryError(_format_error(["nmcli"], result))
        return self.network_status()
