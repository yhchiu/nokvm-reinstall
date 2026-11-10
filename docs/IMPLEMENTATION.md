# Implementation status and risk register

This is an **experimental engineering prototype**, not a tested bare-metal
reimager. The uploaded Debian 13 script and its manual-installer safety model
have been kept. This document distinguishes implemented software from hardware
acceptance tests and features still needing work.

## Phase matrix

| Phase | Implementation | Status | Not yet demonstrated |
| --- | --- | --- | --- |
| 1 | Shared `lib/{common,boot,network}.sh`, LF normalization, tests | Implemented | Real GRUB distributions and Secure Boot |
| 2 | Alpine 3.24.4 offline rootfs builder with matching LTS kernel, modules, root-only SSH key, GRUB one-shot | Implemented, **unbooted** | Successful Alpine package assembly and boot on QEMU/physical host |
| 3 | RAM `/init`, DHCP/static-by-MAC, read-only `nokvm-rescue`, no automatic disk writes | Implemented, **unbooted** | NIC firmware coverage and SSH session on each hardware model |
| 4 | Debian 13 and Ubuntu 24.04 debootstrap/finalize, Alma/Rocky plan adapters | **Partial** | Debian/Ubuntu boot validation; RPM installer backend not implemented |
| 5 | Proxmox VE 9 staged kernel/package conversion, pinned signing key, bridge **plan only** | Implemented, **unverified** | PVE boot and service validation; bridge safe apply/rollback |
| 6 | kexec kernel check/load/unload/guarded execute | Implemented, **unverified** | Actual kexec transition and fallback testing |
| 7 | takeover-style pivot_root PoC under private mount/PID namespace only | **Simulation only** | Real PID 1 takeover deliberately not implemented |

"Implemented" is source code, **not** a success claim on real servers. Do not
use this revision to erase a production disk without first testing its exact
hardware, firmware and network topology in a lab.

## Architectural decisions

- Separate *entry methods* (GRUB/kexec/takeover research) from the RAM rescue
  and its target adapters.
- Existing Debian 13 installer stays independent; GRUB one-shot is the
  recommended/default boot hand-off mechanism.
- The full Alpine rootfs, SSH daemon, matching kernel modules and signing-key
  verified APK packages are staged **before reboot**. No network package
  download is required to bring up SSH in RAM.
- Alpine tarball integrity is currently verified against the **same-mirror
  HTTPS SHA256SUMS**; this does **not** substitute for independent OpenPGP
  signature verification/pinning of Alpine release signing keys.
- No automatic partitions, formatting, or reboot. The target adapter explicitly
  requires a mounted ext4 block filesystem. GRUB install requires a second
  typed confirmation identifying the whole disk.
- Key-only SSH with prebuilt host key; the saved fingerprint should be verified
  from another machine before login to the RAM rescue.
- Proxmox does not change host networking automatically. Moving the address to
  `vmbr0` over SSH needs an independent, fail-safe rollback mechanism.
- A PID 1 takeover on a real host is too hazardous for an unverified generic
  script. The phase 7 prototype exists exclusively inside an `unshare` sandbox.

## Known constraints

- Only x86_64, GRUB2, non-Secure-Boot default entry.
- One physical NIC, DHCP or one IPv4+on-link gateway. No VLAN, bonding,
  policy routing, `/32` off-subnet gateway, or IPv6-only uplink.
- RPM distro adapters are plan-only. Alma/Rocky should currently use their
  native verified installer workflows outside this rescue adapter.
- Target root only ext4 on a direct partition; EFI requires an already mounted
  ESP. No automatic target storage layout, LVM, RAID, ZFS, LUKS or swap.
- `target finalize` installs GRUB and does **not** perform a real boot test.
- Diskless Alpine with all kernel modules packed in initramfs can be large.
  The current builder imposes conservative free space and RAM preconditions,
  which do not guarantee success for every machine.
- Kernel and firmware compatibility must be tested, especially for NICs.
- The original boot files and host GRUB scripts are edited during `prepare`,
  not the disk partitions. `arm` selects a single next boot only if supported.

## Local tests performed

On the development sandbox, run `make check`. This checks shell syntax and
Python `unittest` tests for safety guards, validation, CLI choices, GRUB
one-shot state manipulation via mocks, and read-only PID 1 source policy.

**Not performed in this sandbox:** Alpine/APK network build, EFI/BIOS GRUB
entry acceptance test, QEMU boot, SSH session over real NIC, Debian/Ubuntu
install onto test disk, Proxmox kernel reboot, kexec kernel transition, and
sandbox pivot_root requiring CAP_SYS_ADMIN.

## Hardware acceptance gate (must be done before production)

1. Boot generated rescue in QEMU under BIOS and UEFI; check PID 1, sshd,
   host-key fingerprint, and DNS/route. Test both DHCP and static-by-MAC.
2. Reboot deliberately with network disconnected and verify one-shot GRUB
   fallback when host has external power reset.
3. On a disposable VM disk: partition manually, run Debian and Ubuntu target
   bootstraps, finalize GRUB, reboot and prove SSH login.
4. On a separate Debian test VM: run PVE staged install and reboot kernel,
   review bridge candidate; validate manual rollback before any network reload.
5. Test kexec `load`/`unload` first; only test `execute` on disposable systems
   with true out-of-band power control.
6. Test namespace-only takeover simulation on a disposable Linux VM. Do not
   enable a real-PID-1 takeover until the mechanism is re-designed and tested
   across current systemd versions and storage layouts.
