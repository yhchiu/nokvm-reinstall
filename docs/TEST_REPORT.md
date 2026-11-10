# Test report — 2026-11-10

Base commit: `98f88c22311f78f674eb950582abcc25fa15e780`.
The results below include the rescue-build and Debian install fixes committed
after that revision. They are not a production-ready claim.

## Host

Disposable test machine `lab-bios-host`, Debian 12 (bookworm), kernel
`6.1.0-23-amd64`, QEMU 7.2 with KVM. The only physical disk is `sda`
(ST500NM0011, WWN `<redacted-wwn>`). It was not partitioned, formatted, or
used as an install target. GRUB `next_entry` was left unset, and `uname -r`
stayed `6.1.0-23-amd64` (the host was not rebooted).

KVM was enabled only by a host-local `PATH` wrapper around
`qemu-system-x86_64`. That wrapper is not part of this repository.

## Executed

- `make check`: **27 Python tests passed**. `bash -n`, `sh -n`, and ShellCheck
  (`-S error`) also passed on that host.
- `rescue prepare --network dhcp` built an Alpine 3.24.4 RAM image. apk-tools
  3 reported five `fchmodat2` permission warnings on this 6.1 kernel; the
  build restored those five special modes and continued. Boot files:

  - `vmlinuz-lts` `3504e27e6802231fed95f12e46998e73bfe1653a8ca682d448cdc559bbfc6e3e` (14611456 bytes)
  - `initramfs-rescue.gz` `0e644405926c9219c601b6805bb1995aeec111e94138d09d1a235e466c7cbd26` (171068632 bytes)

- `NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK tests/qemu-install-e2e.sh debian13`
  installed Debian 13 onto a new 12 GB qcow2 (virtio disk, SeaBIOS, e1000).
  The installer VM was synced and unmounted before QEMU was stopped. First
  boot reported:

  - `PRETTY_NAME="Debian GNU/Linux 13 (trixie)"`
  - `default via 10.0.2.2 dev eth0`
  - `ssh` is `active`
  - `QEMU full-install E2E PASS: debian13`

  The target initramfs build did not warn that `fsck.ext4` was missing.
  A separate probe with Debian GRUB 2.12-9+deb13u2 read an ext4 filesystem
  created by Alpine mke2fs 1.47.4 with its default features, including
  `orphan_file` and `metadata_csum_seed`.

## Not executed

- UEFI/OVMF rescue or install boot.
- Ubuntu 24.04, AlmaLinux 9, and Rocky Linux 9 first boot.
- Proxmox package install and bridge apply/rollback.
- `kexec execute` and live PID 1 takeover.
- Reboot of the physical host into the staged rescue, or any install onto `sda`.

`make check` guards regressions. It does not show that the remaining install
paths boot.
