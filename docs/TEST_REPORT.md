# Test report — 2026-11-12

Base commit: `98f88c22311f78f674eb950582abcc25fa15e780`.
HEAD when `git fsck --full` was re-run: `42788bd6a80e328838cada28cff0e7394d609a03`.
`git fsck --full` exited 0 and printed no errors.
This tree is not production-ready. A blank cell is not a pass; every missing
run is written as **未測**.

## Host

Disposable test machine `lab-bios-host`. When this report started it was
Debian 12 (bookworm), kernel `6.1.0-23-amd64`, with QEMU 7.2 and KVM. The
only physical disk is `sda` (ST500NM0011, WWN `<redacted-wwn>`). This
machine has no `/sys/firmware/efi`, so UEFI evidence can only come from
QEMU/OVMF. A later BIOS install from the static rescue replaced that
Debian 12 system with Debian 13. See the matrix row below.

KVM was enabled only by a host-local `PATH` wrapper around
`qemu-system-x86_64`. That wrapper is not part of this repository.

Recovery if a later physical test destroys this host: reinstall remotely.
The only disk is `sda` (ST500NM0011, WWN `<redacted-wwn>`). The
address is `203.0.113.10/29`, gateway `203.0.113.9`, MAC
`02:00:00:00:00:01`. Before the one-shot tests the running kernel was
`6.1.0-23-amd64`. The DHCP one-shot returned to that Debian 12 system
before the disk was overwritten. Do not assume SSH still works after
kexec or live takeover.

## Unit checks

- `make check`: **28 Python tests passed**. `bash -n`, `sh -n`, and ShellCheck
  (`-S error`) also passed on that host.
- `rescue prepare --network dhcp` built Alpine 3.24.4. apk-tools 3 reported
  five `fchmodat2` permission warnings; the build restored those five modes.

| File | SHA256 | Bytes |
| --- | --- | --- |
| `vmlinuz-lts` | `3504e27e6802231fed95f12e46998e73bfe1653a8ca682d448cdc559bbfc6e3e` | 14611456 |
| `initramfs-rescue.gz` | `0e644405926c9219c601b6805bb1995aeec111e94138d09d1a235e466c7cbd26` | 171068632 |

## Install and entry matrix

Command for a QEMU install, once a DHCP rescue is prepared:

```bash
NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK \
  tests/qemu-install-e2e.sh DISTRO /path/to/private_key
```

The script uses a new 12 GB qcow2 only. It syncs and unmounts the guest
filesystem before stopping the installer VM. First boot must show
`/etc/os-release`, an IPv4 default route, an active SSH service, and
`DNS_OK` from `getent ahostsv4` of that distro's mirror.

| Distro | Firmware | Network | Where | Result | Log |
| --- | --- | --- | --- | --- | --- |
| Debian 13 | BIOS | DHCP | QEMU virtio/e1000 | Pass: trixie, `default via 10.0.2.2 dev eth0`, `ssh` active, `DNS_OK`. Repeated after the interrupt test | host `/root/nokvm-debian-bios.log`, `/root/nokvm-interrupt.log` (not in git) |
| Debian 13 | UEFI | DHCP | QEMU OVMF/virtio/e1000 | Pass: trixie, `default via 10.0.2.2 dev eth0`, `ssh` active, `DNS_OK` | host `/root/nokvm-uefi-debian.log` (not in git) |
| Ubuntu 24.04 | BIOS | DHCP | QEMU virtio/e1000 | Pass: `Ubuntu 24.04 LTS` noble, `default via 10.0.2.2 dev eth0`, `ssh` active, `DNS_OK` | host `/root/nokvm-ubuntu-bios.log` (not in git) |
| Ubuntu 24.04 | UEFI | DHCP | QEMU OVMF/virtio/e1000 | Pass: `Ubuntu 24.04 LTS` noble, `DNS_OK`. Used the zstd side-build rescue, not `/boot/nokvm-rescue` | host `/root/nokvm-uefi-rest.log` (not in git) |
| AlmaLinux 9.8 | BIOS | DHCP | QEMU virtio/e1000 | Pass: `AlmaLinux 9.8 (Olive Jaguar)`, `default via 10.0.2.2 dev eth0`, `sshd` active, `DNS_OK` | host `/root/nokvm-alma-bios.log` (not in git) |
| AlmaLinux 9.8 | UEFI | DHCP | QEMU OVMF/virtio/e1000 | Pass: `AlmaLinux 9.8 (Olive Jaguar)`, `default via 10.0.2.2 dev eth0`, `sshd` active, `DNS_OK` | host `/root/nokvm-rpm-uefi.log` (not in git) |
| Rocky Linux 9.8 | BIOS | DHCP | QEMU virtio/e1000 | Pass: `Rocky Linux 9.8 (Blue Onyx)`, `default via 10.0.2.2 dev eth0`, `sshd` active, `DNS_OK` | host `/root/nokvm-rocky-bios.log` (not in git) |
| Rocky Linux 9.8 | UEFI | DHCP | QEMU OVMF/virtio/e1000 | Pass: `Rocky Linux 9.8 (Blue Onyx)`, `default via 10.0.2.2 dev eth0`, `sshd` active, `DNS_OK` | host `/root/nokvm-rpm-uefi.log` (not in git) |
| Alpine rescue | BIOS | DHCP | QEMU | Pass: key-only SSH during the Debian install run | same install log |
| Alpine rescue | BIOS | static | QEMU | Pass: `10.0.2.15/24`, gateway `10.0.2.2`, one global IPv4, one default route, MAC `02:00:00:00:00:01`. `arm` refused. Host GRUB unchanged | host `/root/nokvm-static-ssh.log` (not in git) |
| Alpine rescue | UEFI | DHCP | QEMU | Pass: OVMF ESP boot and key-only SSH during the Debian 13 UEFI install | host `/root/nokvm-uefi-debian.log` (not in git) |
| Alpine rescue | BIOS | DHCP | physical GRUB one-shot | Pass: Alpine `6.18.62-0-lts`, `eth0` `203.0.113.10/29` via `203.0.113.9`, MAC `02:00:00:00:00:01`. `reboot` did not reset this PID 1; sysrq `b` returned to Debian. The running kernel is now `6.1.0-54-amd64`. `next_entry` is empty. GRUB file hashes unchanged. The rescue did not see `sda` because the ICH10 is `ata_piix` | host SSH session on 2026-11-12 (not in git) |
| Alpine rescue | BIOS | static | physical | Pass: side build copied into `/boot/nokvm-rescue` only for this boot. Alpine `6.18.63-0-lts`, one address `203.0.113.10/29`, gateway `203.0.113.9`, MAC `02:00:00:00:00:01`. `reboot` returned to Debian `6.1.0-54-amd64`. `next_entry` empty. GRUB file hashes unchanged. On that first image `sda` appeared only after `sd_mod` was loaded by hand; WWN `<redacted-wwn>`. A later rebuild that loads `sd_mod` saw `sda` at boot and was the image used to install Debian 13 | host SSH session on 2026-11-12 (not in git) |
| Debian 13 | BIOS | static | physical `sda` | Pass: trixie, kernel `6.12.107+deb13-amd64`, PID 1 `/sbin/init`, `eth0` `203.0.113.10/29` via `203.0.113.9`, MAC `02:00:00:00:00:01`, WWN `<redacted-wwn>`, `ssh` active, `DNS_OK`. Root UUID `<redacted-root-uuid-1>`. GRUB target `i386-pc`. The previous Debian 12 install is gone. Host key `SHA256:<redacted-hostkey-1>` | local SSH session on 2026-11-12 (not in git) |
| Proxmox VE 9 bridge | n/a | DHCP | QEMU copy of the Debian 13 disk | Pass: kernel `7.0.14-28-pve`, `pveproxy` on `8006`, bridge confirm, 60s timeout rollback, and reboot-while-pending rollback. Address `10.0.2.15/24` via `10.0.2.2` on `eth0`. Source qcow unchanged | host `/root/nokvm-proxmox.log` (not in git) |
| kexec execute | n/a | DHCP | QEMU rescue | Pass: `kexec_load_disabled=0` on the boot command line, check, load, unload, execute. `boot_id` changed and key SSH returned. No GRUB one-shot rollback | host `/root/nokvm-kexec.log` (not in git) |
| kexec execute | n/a | static | physical | Pass: Debian `kexec_load_disabled=0`. check, load, unload, load, then execute. `boot_id` changed and Alpine `6.18.63-0-lts` answered SSH with command line `rdinit=/init`, `eth0` `203.0.113.10/29` via `203.0.113.9`, MAC `02:00:00:00:00:01`, and `sda` WWN `<redacted-wwn>`. GRUB was not modified or armed. `reboot` returned to Debian 13 kernel `6.12.107+deb13-amd64`. No GRUB one-shot rollback | local SSH session on 2026-11-12 (not in git) |
| live takeover | n/a | n/a | QEMU copy of the Debian 13 disk | Recorded: sandbox `PoC OK`. Before: kernel `6.12.107+deb13-amd64`, PID 1 `systemd`, systemd 257 (257.13-1~deb13u1). After `daemon-reexec`: PID 1 `/usr/local/sbin/nokvm-takeover-init --reap`, same kernel, secondary SSH still up. Recovery is destroying the VM. Experimental, no rollback. Source qcow unchanged | host `/root/nokvm-takeover.log` (not in git) |
| live takeover | n/a | n/a | physical | Recorded: sandbox `PoC OK`. Before: kernel `6.12.107+deb13-amd64`, PID 1 `systemd`, systemd 257 (257.13-1~deb13u1). After `daemon-reexec`: PID 1 `/usr/local/sbin/nokvm-takeover-init --reap`, same kernel. Rescue SSH on TCP 2222 stayed up. The original SSH on port 22 closed. Experimental, no rollback. Recovery is a remote reinstall | local SSH session on 2026-11-12 (not in git) |
| `debian13-remote-install.sh` | BIOS | DHCP | QEMU copy of the Debian 13 disk | Pass: `prepare --network dhcp`, one-shot armed, installer SSH authenticated, reset, original trixie returned, `NEXT_ENTRY_CLEAR`, source qcow unchanged | host `/root/nokvm-distro-rest.log` (not in git) |

A separate probe showed Debian GRUB 2.12-9+deb13u2 can read ext4 created by
Alpine mke2fs 1.47.4 with default features, including `orphan_file` and
`metadata_csum_seed`. The Debian target initramfs build did not warn that
`fsck.ext4` was missing.

AlmaLinux and Rocky UEFI first failed in a dracut emergency shell:
`systemd-fsck` rejected that same ext4 feature set. The passing runs
formatted the root with `mkfs.ext4 -O ^orphan_file,^metadata_csum_seed`.
OVMF also dropped the NVRAM boot entry after the rescue disk was removed,
so finalize copies signed shim and GRUB to `EFI/BOOT` with a small
`grub.cfg` that finds the root UUID. The ESP fstab line uses `nofail`.
`tests/qemu-install-e2e.sh` copies the current `targets/installer.sh` and
`targets/rpm.sh` into the running rescue before bootstrap.

`make check` does not show that an untested row boots. kexec does not have
GRUB's one-shot rollback. Live takeover stays experimental.

ifupdown2's first network reload during `proxmox install` can leave two
IPv4 default routes, and `systemctl reboot` can leave sshd accepting
logins until the old boot actually stops. The QEMU script waits for SSH
to drop and for exactly one default route before `proxmox verify` and
the bridge steps. A later cold boot of that disk also had one default
route and `8006` listening.

## QEMU failure injection

`NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK tests/qemu-failure.sh` on the same
host, using disposable files only. Log: `/root/nokvm-failure.log` (not in git).

| Case | Result |
| --- | --- |
| `boot.sha256` replaced with a wrong digest | Rejected before QEMU (`CHECKSUM_REJECTED`) |
| Rescue boot with 256 MiB RAM | No SSH (`LOW_RAM_NO_SSH`) |
| `finalize --disk /dev/vda` while the root filesystem is `/dev/vdb` | Refused (`WRONG_DISK_REJECTED`) |
| GRUB `next_entry` on a 128 MiB virtual disk | First boot consumed the entry; second boot used the normal entry (`ONESHOT_CONSUMED`) |

The static and UEFI rescue images were side builds (`NOKVM_RESCUE_WORK` /
`NOKVM_RESCUE_BOOT`). They did not replace `/boot/nokvm-rescue`. After those
runs, `/boot/grub/grub.cfg` was still
`fc7dc1afdbb61e4f631f0f03bfdd53bf17a791746e0893f6343fa218d243f1ea` and
`/etc/grub.d/40_custom` was still
`292e72f875c86f8f1d4fca9f0e4667c6f8644b4c26413e851810f0362684290d`.
`grub-editenv list` printed no `next_entry`.

| Side-build file | SHA256 | Bytes |
| --- | --- | --- |
| static `vmlinuz-lts` | `f1a98c494ca3e640bda504c1cf56cf2f7191ab6b7842a96b30b8a47fae5e6375` | 14611456 |
| static `initramfs-rescue.gz` | `99eefbdf4c883700cec27a3fafec9dc6199db26e1df9a2a0ed13e9648003c3d9` | 171072682 |
| UEFI `initramfs-rescue.gz` | `c130b0be3c25931416c07301af9bac3dcf554d0be77bb5fa0d1abec98a75a66b` | 171072000 |
| AlmaLinux runtime `vmlinuz-lts` | `f1a98c494ca3e640bda504c1cf56cf2f7191ab6b7842a96b30b8a47fae5e6375` | 14611456 |
| AlmaLinux runtime `initramfs-rescue.gz` | `cafaf5df837cda4bc8a40abc32d58ccc28effec6331432652062d042eed1bd13` | 249960038 |
| Rocky runtime `vmlinuz-lts` | `f1a98c494ca3e640bda504c1cf56cf2f7191ab6b7842a96b30b8a47fae5e6375` | 14611456 |
| Rocky runtime `initramfs-rescue.gz` | `29c11cdc7f32917d2ecc2f045a74d84f872a79931e4c3f296c5aa12cd7019aba` | 243114765 |
| Ubuntu side-build `vmlinuz-lts` | `f1a98c494ca3e640bda504c1cf56cf2f7191ab6b7842a96b30b8a47fae5e6375` | 14611456 |
| Ubuntu side-build `initramfs-rescue.gz` | `4e6c735106e1adc2ae6dee43f56559b97c1cf5a87e6d9215f97a80410d19e71f` | 171211805 |

The AlmaLinux and Rocky rescues are side builds. They embed an OCI runtime
tar whose SHA256 was checked by `tools/build-rpm-runtime.sh` against the
digest on the official image page. AlmaLinux tar
`827e6924f3c174380831fd0034c2a168bd0b43a94f0c81c26002be522cfbc7ab`
(image `docker.io/library/almalinux@sha256:465a5007813f19b5ac8a88cd161f3d8dcc6b1958e0c03c31f7c9a1b079d0a7da`).
Rocky tar
`4f4d6b74c33128a4548ea96d93a18b987cf0bdc57c64e6159779fecf054c1195`
(image `docker.io/library/rockylinux@sha256:d644d203142cd5b54ad2a83a203e1dee68af2229f8fe32f52a30c6e1d3c3a9e0`).
Both compressed images fit in the host's RAM and were booted. Host GRUB was
not modified.

## Interrupted install

`NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK tests/qemu-interrupt.sh` killed the
Debian installer VM after `debootstrap` had started and before it finished.
The partial qcow2 did not accept SSH (`INTERRUPT_NOT_INSTALLED`). A new disk
then completed Debian 13 BIOS with `DNS_OK` (`DEBIAN_RERUN_PASS`). Log:
`/root/nokvm-interrupt.log` (not in git).

`git fsck --full` was clean (no output, exit 0) at
`fded9d2ecb0043f52ae4d4eb45c2f40a7ea6522f` before these results were recorded,
and again at `895ba0af54a330a7014d01abed2efc9933556d1c`.
The physical host was Debian 13 after the disk install. kexec returned to
that system. Live takeover then replaced PID 1 and closed port 22. The
rescue SSH on TCP 2222 was still up. That state has no rollback.

## Rerun on 2026-11-13

The physical host was still the old takeover PID 1, which does not reboot
on `SIGTERM`. `reboot -f` returned to the Debian 13 disk: PID 1
`/sbin/init`, kernel `6.12.107+deb13-amd64`, no `/sys/firmware/efi`, host
key `SHA256:<redacted-hostkey-1>`. `make check` then
passed 30 Python tests, `bash -n`, and ShellCheck. KVM still comes from a
host-local `/usr/local/bin/qemu-system-x86_64` wrapper that adds
`-accel kvm`. That wrapper is not in this repository.

`NOKVM_RUN_REPRO=YES tests/repro-rescue.sh` built the rescue twice with the
same operator key, DHCP settings, `SOURCE_DATE_EPOCH=1700000000`, host key,
and root hash. Both initramfs hashes matched (`REPRO_RESCUE_OK`). A third
build with another host key did not (`REPRO_HOSTKEY_DIFFERS`). The Alpine
minirootfs pin is
`cdaa38cb8de3537967ee5b6c9b6cd00cc962da2b018e6eea48696bb274923012`.
Log: `/root/nokvm-repro.log` (not in git).

The QEMU rerun used new qcow2 files only. Logs: `/root/nokvm-qemu-run.log`,
`/root/nokvm-qemu-run2.log`, and `/root/nokvm-qemu-run3.log` (not in git).
Every install printed `DNS_OK` and `QEMU full-install E2E PASS`.

| Distro | Firmware | Result |
| --- | --- | --- |
| Debian 13 | BIOS | Pass, 2026-11-13T12:35:14Z |
| Debian 13 | UEFI | Pass, 2026-11-13T13:32:07Z |
| Ubuntu 24.04 | BIOS | Pass, 2026-11-13T12:39:58Z |
| Ubuntu 24.04 | UEFI | Pass, 2026-11-13T13:36:46Z |
| AlmaLinux 9.8 | BIOS | Pass, 2026-11-13T13:05:40Z |
| AlmaLinux 9.8 | UEFI | Pass, 2026-11-13T13:15:29Z |
| Rocky Linux 9.8 | BIOS | Pass, 2026-11-13T13:21:19Z |
| Rocky Linux 9.8 | UEFI | Pass, 2026-11-13T13:26:34Z |

The AlmaLinux and Rocky runtimes were built again from the same official
digests recorded above. Proxmox was not installed again.

`tests/qemu-kexec.sh` printed `KEXEC_QEMU_PASS` and `KEXEC_RESET_OK` for a
copy of the Debian 13 BIOS disk. GRUB files and `PRETTY_NAME` matched after
`system_reset`. `tests/qemu-takeover-live.sh` printed `TAKEOVER_REBOOT_OK`
for that Debian disk and for the Ubuntu 24.04 BIOS disk. Both came back
with the same `PRETTY_NAME` after `kill -TERM 1`. The source qcow files
were unchanged. The BIOS physical round is the next section. This tree is
not production-ready.

## BIOS physical round on 2026-11-13

The host is Supermicro X8DTN, AMI BIOS `080015` dated 2009-08-04. There is
no `/sys/firmware/efi`. The uplink with carrier is `eth0`, Intel 82576
`8086:10c9`, driver `igb`, MAC `02:00:00:00:00:01`. The second port
`enp10s0f1` (`02:00:00:00:00:02`) is down and was not used. The disk is
`sda` ST500NM0011, WWN `<redacted-wwn>`, behind ICH10 `ata_piix`.
There is no IPMI tool and no BMC path was used.

| Step | Result |
| --- | --- |
| GRUB one-shot rescue | Pass. Alpine 3.24.4, kernel `6.18.63-0-lts`, `eth0` `203.0.113.10/29`, `sda` WWN `<redacted-wwn>`. Rescue host key `SHA256:<redacted-rescue-hostkey-1>`. After prepare, `grub.cfg` was `b426363b14f19de101c2cba4f2d50284228b3360829c0922525f889a9079ce88` and `40_custom` was `72ab15829a9b9fd866f324701a492e36226666e648b8ca6cc456eda1ad73945b`. `reboot -f` returned to the Debian 13 that was on the disk then (root UUID `<redacted-root-uuid-1>`) with those same GRUB hashes. `grub-editenv list` showed an empty `next_entry`. That disk was overwritten next, so those hashes are historical |
| Debian 13 reinstall | Pass. WWN and model were checked before `parted`. Typed confirms were `BOOTSTRAP debian13 /dev/sda1` and `INSTALL-GRUB /dev/sda`. New root UUID `<redacted-root-uuid-2>`, GRUB `i386-pc` (`grub-pc` `2.12-9+deb13u2`). `PRETTY_NAME` Debian GNU/Linux 13 (trixie), kernel `6.12.107+deb13-amd64`, PID 1 `/sbin/init`. `eth0` `203.0.113.10/29` via `203.0.113.9`, `nameserver 1.1.1.1`, `getent` of `deb.debian.org` printed `DNS_OK`. Host key `SHA256:<redacted-hostkey-2>`. The previous host key and root UUID are gone |
| kexec | Pass. Side build only. GRUB was not armed. Command line `rdinit=/init kexec_load_disabled=0`. Rescue kernel `6.18.63-0-lts`, rescue host key `SHA256:<redacted-rescue-hostkey-2>`. Reboot printed `KEXEC_PHYSICAL_OK` and returned the same Debian host key. `grub.cfg` `53efc685759256e28adee4d5cea47d33e6d00914956615a7d12da8e1c142a785` and `40_custom` `894dd8e4ca1bb62e055f674f9390a39c4643ebdd1014702feef000c47e36a003` matched before and after. `grub-editenv list` was empty |
| takeover | Pass. The first `live-prepare` failed with `ENOSPC` because `du -sk` does not follow a symlink at `/root/nokvm-rescue/rootfs`, so the tmpfs was too small. A bind mount of the real rootfs made `du` report 256072 KiB, with 15817612 KiB available. Prepare then printed `PREPARE_OK`. Port 2222 used the rescue host key above. After `live-execute`, PID 1 was `nokvm-takeover-init --reap` and the kernel was still `6.12.107+deb13-amd64`. `kill -TERM 1` dropped the session. The next poll of port 22 was the Debian host key, PID 1 `systemd`, the same address, and the same two GRUB hashes. `TAKEOVER_PHYSICAL_OK` |

Physical UEFI was not run. Supermicro FAQ 20480 says the X8 AMI BIOS does
not support UEFI, and FAQ 17261 says there is no UEFI BIOS update for the
X8DTx boards. Installing a GPT/ESP system and rebooting would leave this
firmware with nothing it can boot, and this host has no IPMI console. That
row is not a pass. This tree is not production-ready.
