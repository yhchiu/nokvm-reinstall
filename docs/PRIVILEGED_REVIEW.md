# Privileged operations review

Date: 2026-11-13. This note lists the actions that can destroy a remote
system or replace its running kernel and PID 1. It is waiting for the
operator to read it. Reading it does not by itself make the tree
production-ready. The status sentence in `README.md` stays
"not production-ready".

Evidence for the results named below is in `docs/TEST_REPORT.md`.

## Rescue build

`rescue/build.sh` downloads a pinned Alpine minirootfs, installs packages,
generates or copies an SSH host key, sets a root password hash, and packs
an initramfs. A wrong pin, a substituted tarball, or a leaked host key
changes who can log into the rescue. The default host key and root hash
are random. The same operator key, network settings, `SOURCE_DATE_EPOCH`,
host key, and root hash produced the same initramfs twice
(`REPRO_RESCUE_OK`). A different host key changed the hash.

## GRUB one-shot

Arming the rescue edits GRUB and sets `next_entry` for one boot. A rescue
that cannot bring up SSH leaves the machine on the rescue until it is
rebooted, or unbootable if GRUB itself is wrong. On this BIOS host the
one-shot Alpine rescue answered SSH, and `reboot -f` returned to the Debian
system that was on the disk at that time. `next_entry` was empty afterward.
That disk was then overwritten, so those GRUB hashes are historical.

## Disk overwrite

The Debian 13 install formats the confirmed partition and installs GRUB to
the confirmed disk. The typed phrases were `BOOTSTRAP debian13 /dev/sda1`
and `INSTALL-GRUB /dev/sda`. The WWN `<redacted-wwn>` and model
`ST500NM0011` were checked before `parted`. The previous Debian system is
gone. The new root UUID is `<redacted-root-uuid-2>`, the
address is `203.0.113.10/29`, and DNS resolved `deb.debian.org`.

## kexec

`entry/kexec.sh` loads the rescue kernel with
`rdinit=/init kexec_load_disabled=0` and then executes it. GRUB is not
changed and there is no one-shot entry to fall back to. Recovery is a
reboot into the existing boot menu. On this host the reboot returned to
Debian 13 with the same host key and the same `grub.cfg` and `40_custom`
hashes. QEMU checked the same recovery with `system_reset` on a disposable
disk (`KEXEC_RESET_OK`).

## PID 1 replacement

`entry takeover live-execute` is off unless
`NOKVM_ENABLE_LIVE_TAKEOVER=I_ACCEPT_UNRECOVERABLE_PID1_FAILURE`,
`--experimental-live`, `--oob-confirmed`, a second SSH session on port
2222, and the phrases `I ACCEPT POSSIBLE KERNEL PANIC` and
`REPLACE LIVE PID1 NOW` are all present. It replaces systemd with
`nokvm-takeover-init`. That process reboots on `SIGTERM` or `SIGINT`.
There is no live switch back to systemd.

On this host, PID 1 became `nokvm-takeover-init --reap`. `kill -TERM 1`
dropped SSH. Port 22 then came back as Debian 13, PID 1 `systemd`, with
the same host key and the same GRUB hashes. QEMU Debian 13 and Ubuntu
24.04 did the same (`TAKEOVER_REBOOT_OK`). The kernel did not change
during the takeover itself.

The first prepare on this host failed with `ENOSPC`. `du -sk` does not
follow a symlink used as the rescue root, so the RAM filesystem was too
small. A bind mount of the real rootfs was large enough, and prepare then
succeeded. Low available memory still refuses the prepare.

## Not covered

Secure Boot, RAID, LVM, automatic partitioning, and more than one NIC with
carrier are out of scope. Ubuntu, AlmaLinux, Rocky, and Proxmox were not
installed on this disk. Physical UEFI was not run. This Supermicro X8DTN
AMI BIOS cannot boot UEFI (Supermicro FAQ 20480 and FAQ 17261), and the
host has no IPMI console. A GPT/ESP install was not attempted.

## Operator check

Accepting this note means you have read the five actions above and the
BIOS results in the test report. The physical UEFI row is still not a
pass. Do not change the status sentence to production-ready on the basis
of this file alone.
