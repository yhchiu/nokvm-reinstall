# Architecture, status, and release safety (2026-11-10)

**Engineering implementation does not imply that a remote reinstall has been
validated on a real machine.** The new adapters, Proxmox rollback and takeover
backend are still experimental. Never test their destructive or kernel/PID-1
paths on a server without an independent OOB recovery method.

## Phase matrix

| Phase | Delivered in code | Required acceptance before production |
|---|---|---|
| 1 | Reusable boot/network/security helpers; original Debian 13 installer retained | GRUB2 variants and storage layouts |
| 2 | Offline Alpine RAM image builder, matching kernel/modules, SSH and optional verified RPM runtime | Build image, actual boot with UEFI/BIOS |
| 3 | RAM init, DHCP/static by MAC, read-only diagnostics, key-only SSH | QEMU SSH, firmware, NIC compatibility |
| 4 | Debian 13, Ubuntu 24.04 via debootstrap, AlmaLinux 9/Rocky 9 via staged DNF installroot; BIOS/EFI finalize | QEMU full reinstall and boot for EACH target; rpm GPG/bootstrap with current repos |
| 5 | Proxmox VE 9 staged install + guarded `vmbr0` apply/confirm/rollback | PVE kernel boot, live network failure/injected reset, systemd boot timer |
| 6 | kexec check/load/unload and double-confirmed execute | Real kernel transition and power-cycle fallback in VM |
| 7 | Takeover sandbox plus **experimental** live systemd PID-1 reexec/pivot-root research backend | Multiple current systemd versions; success, recovery, memory/mount stress tests |

## Source-to-target separation

- Entry methods (GRUB, kexec, experimental takeover) are independent of target.
- GRUB one-shot RAM rescue is the recommended route; `kexec` and takeover have
  no guaranteed recovery and are never the default.
- RAM rescue starts SSH without network package downloads, and mounts **no
  block devices** automatically.
- Target bootstrap is enabled only after mounting an explicit ext4 block
  partition, with typed confirmation; bootloader installation is a separate
  confirmation on the whole disk. Partitioning/formatting remains manual.
- Target networking pins the uplink name with a MAC-matched systemd `.link`.
  Only one physical uplink, simple on-link IPv4, and DHCP are supported.
- Private key authentication is required for rescue and target root SSH.

## RPM installation adapter

This is **not** `dnf` running against Alpine's musl user space. Instead:

1. Obtain and independently verify an official AlmaLinux 9 or Rocky 9 OCI
   image digest. `tools/build-rpm-runtime.sh` requires `@sha256:...` and uses
   `podman/docker create+export` (not container startup) to produce a tar.
2. Record the exported tar SHA256. A checksum identifies exact bytes; it is
   **not** proof of upstream authenticity unless the OCI image digest and
   publisher have been independently verified.
3. Stage this tar via `rescue prepare --rpm-runtime ... --rpm-runtime-sha256
   ... --rpm-runtime-distro almalinux9|rocky9`, creating a DNF runtime inside
   the RAM initramfs. This substantially increases memory requirements.
4. Within rescue, `target bootstrap --distro ...` binds only the manually
   mounted target filesystem into the matching runtime, uses DNF's
   `--installroot` and enforces package signature verification. Basic system,
   kernel, SSH, NetworkManager, SELinux and network config are installed.
5. Run `target finalize --distro ... --disk ...` after reviewing the target.
   BIOS/UEFI bootloader setup is still a significant compatibility risk.

Alma/Rocky repository signature checking varies: DNF package GPG checks are
mandatory; separate repo-metadata signatures may be disabled in official
repositories. Do not use an image with a forged release key or unverified
package sources. The first boot relabels SELinux using `.autorelabel`.

## Proxmox VE 9 remote bridge transaction

`bridge-plan` writes `/var/lib/nokvm-reinstall/proxmox/interfaces.proposed`
without applying it. `bridge-apply --timeout 180` requires a *simple, on-link,
physical NIC* configuration and an SSH session. Before changes, it:

1. Copies `/etc/network/interfaces` into protected state.
2. Creates the `bridge.pending` marker.
3. Installs a systemd rollback service with a **current-session
   `OnActiveSec` timer**, confirms the timer is active, and separately
   **enables** a boot-only `OnBootSec` timer for unexpected reboot recovery.
   The boot timer must NOT be started during the current uptime because that
   can fire immediately after its `OnBootSec` threshold has passed.
4. Replaces the interfaces config atomically and executes `ifreload -a`.
5. Requires `bridge-confirm` from a **different SSH TCP connection** and
   verifies both IP on `vmbr0` and default route before disabling timers.

If unconfirmed, the persistent rollback service restores the old file and
attempts `ifreload -a`. A broken kernel, bootloader, systemd, disk, firewall,
network stack or power supply is **outside this rollback guarantee**.

## Experimental takeover: NOT supported for production

`entry takeover live-prepare --oob-confirmed` checks systemd PID 1 and memory,
stages a full Alpine rootfs into tmpfs, compiles a *static* C helper, and
starts a second SSH server on TCP 2222. After connecting to it, run `touch
/ssh-confirmed` from that second SSH session to explicitly prove access.

An unused staging tree can be removed before takeover with `entry takeover
live-cleanup` (typed confirmation).

`live-execute --experimental-live --oob-confirmed` additionally requires
`NOKVM_ENABLE_LIVE_TAKEOVER=I_ACCEPT_UNRECOVERABLE_PID1_FAILURE`, two typed
confirmations, and an existing RAM stage. It bind-mounts the helper onto
systemd's executable path, calls `systemctl daemon-reexec`, and the helper
*attempts* `pivot_root` into RAM before becoming PID 1. The technique depends
on systemd implementation details and can fail or panic. `SIGTERM` or
`SIGINT` to that PID 1 calls `reboot(RB_AUTOBOOT)`. That reboot returned to
the disk system on QEMU Debian 13, QEMU Ubuntu 24.04, and this BIOS host.
There is no live rollback to the old init. Takeover is not the default path.

The prior `takeover simulate` remains a fully isolated mount/PID-namespace
proof-of-concept.

## Test evidence and remaining work

Run `make check`: shell syntax + static/dry-run safeguards + Python regression
suite. Optional `tests/qemu-rescue-ssh.sh PRIVATE_KEY` boots actual prebuilt
DHCP rescue into a diskless VM and SSHes using the saved host key. Optional
`tests/qemu-install-e2e.sh DISTRO PRIVATE_KEY` constructs and attaches **a new
12 GB ephemeral qcow2 disk only**, installs a selected target, then attempts
first boot and SSH verification. It will not run without
`NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK`.

Both QEMU tests need a locally prepared rescue artifact and QEMU; the CI unit
suite intentionally does not run installation or boot tests on hosted CI
machines. On 2026-11-10 a disposable Debian 12 host built the Alpine rescue
and completed `tests/qemu-install-e2e.sh debian13`: SeaBIOS, a new 12 GB
virtio qcow2, then a first boot with a default route and `ssh` active. On
2026-11-11 the same host completed that install with `NOKVM_FIRMWARE=uefi`
through `DNS_OK`, plus a side-build static rescue and the failure-injection
script. The host's physical disk was not modified and the host was not
rebooted. Ubuntu 24.04, AlmaLinux 9.8, and Rocky Linux 9.8 have since passed
the same BIOS and UEFI DHCP first-boot check, including DNS. An install
killed during `debootstrap` did not boot, and the original
`debian13-remote-install.sh` one-shot was consumed inside a disposable
Debian VM. A copy of that Debian disk then installed Proxmox VE 9,
confirmed `vmbr0`, and rolled the bridge back on a timeout and on a
reboot while the change was still pending. QEMU kexec then switched to
the rescue kernel and the same key SSH session came back; that path has
no GRUB one-shot rollback. The rescue kernel leaves `kexec_load`
disabled unless the boot command line sets `kexec_load_disabled=0`.
Live takeover on copies of the Debian 13 and Ubuntu 24.04 disks replaced
PID 1, then `SIGTERM` rebooted each copy back to the same installed system.
The physical BIOS host has since booted a Debian 13 install from the rescue,
with the static address and DNS. Physical kexec switched that host to the
rescue kernel and a reboot returned to Debian 13. There is no GRUB one-shot
for kexec. Physical takeover then replaced PID 1, and `SIGTERM` rebooted
back to the same Debian 13 host key and GRUB files. See `docs/TEST_REPORT.md`.

## Support scope for this machine

| Item | Recorded value |
| --- | --- |
| Board | Supermicro X8DTN |
| Firmware | AMI BIOS `080015`, 2009-08-04. No `/sys/firmware/efi` |
| NIC | Intel 82576 `8086:10c9`, driver `igb`. Carrier on `eth0` `02:00:00:00:00:01` only. `enp10s0f1` is down |
| Disk | `sda` ST500NM0011, WWN `<redacted-wwn>`, ICH10 `ata_piix` |
| Address | `203.0.113.10/29` via `203.0.113.9`, DNS `1.1.1.1` |

BIOS on that combination has one successful Debian 13 install, plus reboot
recovery for the one-shot rescue, kexec, and takeover. UEFI on that
combination was not run: Supermicro's X8 FAQ says this AMI BIOS family has
no UEFI boot mode and no UEFI BIOS update. QEMU/OVMF remains the only UEFI
evidence. Ubuntu, AlmaLinux, Rocky, and Proxmox were not installed on this
disk.

### Release gate

Do not advertise the new code as production-ready. The checks below are the
current record, not a waiver:

- CI lint with ShellCheck and unit tests: passed on the test host (`make check`, 30 Python tests). Operator review of privileged actions is still open. See `docs/PRIVILEGED_REVIEW.md`.
- Pinned Alpine minirootfs and a repeatable initramfs: passed when the operator key, network, epoch, host key, and root hash match.
- QEMU BIOS and UEFI first-boot SSH and DNS: passed for Debian 13, Ubuntu 24.04, AlmaLinux 9.8, and Rocky Linux 9.8.
- Proxmox live bridge success, timeout rollback, and reboot-during-pending: earlier QEMU result, not rerun, and not installed on this disk.
- kexec and takeover reboot-back: passed in QEMU, and on this BIOS host. Neither path is the default.
- Physical UEFI: not run. This X8DTN cannot boot UEFI.

The status sentence stays "not production-ready" until an operator accepts
the privileged-operations note. A physical UEFI pass still needs a different
machine.
