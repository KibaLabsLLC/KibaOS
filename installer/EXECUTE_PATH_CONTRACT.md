# Installer execution validation

This document defines what an execute-path test must prove. It is a public test
contract, not a record of a particular machine or run.

## Disposable boundary

The test uses a disposable virtual disk or a machine whose contents can be
restored. It must never see a host disk, production key, private account, or
real user data. The test environment is created before the run and removed
after cleanup is verified.

The minimum fixture is a sparse loop device, a disposable VMware guest disk,
or another explicitly disposable target. It must prove `no host boot disk` in
the target set and must not fabricate EFI state, signatures,
mounts, loop devices, or passing results. `KIBAOS_EXECUTE_PATH_TEST=1` is an
opt-in switch and is valid only inside that disposable boundary.

## Required assertions

The old plain and LUKS2 paths are not accepted by the mandatory verified
profile. The verified path must prove:

1. The selected disk identity is shown and confirmed immediately before the
   destructive boundary.
2. The six-partition verified layout and filesystem creation match the plan.
3. LUKS2, alongside, ext4, XFS, file swap, and A/B snapshot requests are refused
   before partitioning rather than silently downgraded.
4. Packages are acquired from the expected repository and installed.
5. The filesystem table and signed UKI entries point at the created system.
6. The first boot reaches a login and a usable session with a read-only root.
7. `/home`, `/var/lib/flatpak`, and `/var/cache/flatpak` accept writes while the
   verified root remains read-only.
8. A normal-root integrity failure enters the signed recovery partition, and a
   recovery failure does not fall back to an unverified root.
9. An interrupted run leaves a journal, a diagnostic path, and a documented
   recovery action.
10. Cleanup removes temporary mappings, mounts, loops, and test credentials.

The record is the full disposable execute-path evidence. Package selection
and archive reachability are checked before any destructive disk operation.
When automatic staging has enough workspace headroom, package downloads and
signature verification also finish before the disk changes. When the installer
chooses the target disk to keep the live system within its memory budget,
packages are downloaded after formatting and verified before pacstrap. The
journal records which route ran and where a failure left the disk. The evidence
must also show `First boot reaches the greeter`. Factory rollback is replaced
by the signed recovery partition; no unverified factory rollback claim is
allowed. The machine-readable journal is part of the evidence,
including the reversibility boundary and cleanup result.

`installer/tests/test-execute-path-gate.sh` is a safe pre-acquisition fixture.
It checks the loop-backed refusal and cleanup path, but does not prove partitioning,
filesystem creation, pacstrap, bootloader installation, first boot, or signed
recovery. Those claims remain open until the named disposable VM provides them.

Structural tests and mocks may prove argument handling, but they must be
labelled as mocks. They cannot be reported as proof of partitioning, booting,
or recovery.
