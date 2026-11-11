# Experimental multi-distribution interface

Keep using `./debian13-remote-install.sh` for the existing Debian Installer
workflow. New features use `./bin/nokvm-reinstall` and are not production-ready.

## Host: prepare Alpine RAM rescue

```shell
sudo ./bin/nokvm-reinstall rescue check
sudo ./bin/nokvm-reinstall rescue prepare --ssh-key /root/.ssh/id_ed25519.pub
sudo ./bin/nokvm-reinstall rescue status
# Store the printed rescue host key fingerprint on your local PC.
sudo ./bin/nokvm-reinstall rescue arm
# Reboot is a separate, manual action only after readiness review.
```

The installer builds an Alpine 3.24.4 rootfs and packages its kernel, matching
modules, SSH server, key, networking scripts and target adapters into RAM-based
initramfs. `prepare` needs outbound HTTPS, chroot, root privileges, and free
space. If no 2 GiB+ RAM or 768 MiB free under /boot, it fails closed. This
builder has **not** been verified with a complete Alpine download in this
execution environment.

On rescue boot:

```shell
ssh root@SERVER_IP
nokvm-rescue
nokvm-reinstall target list
nokvm-reinstall target plan --distro debian13
```

Verify SSH host-key fingerprint against the file saved during `prepare`. The
rescue does not mount or overwrite the original system disk.

## Target bootstrap (requires manually partitioned/mounted disposable disk)

```shell
# In RAM rescue ONLY, after manually creating ext4 root/ESP filesystems:
mount /dev/vda2 /mnt/target
# If UEFI, mount the previously created EFI System Partition:
# mkdir -p /mnt/target/boot/efi && mount /dev/vda1 /mnt/target/boot/efi

nokvm-reinstall target bootstrap --distro debian13 --root /mnt/target \
  --hostname test.example --ssh-key /root/.ssh/authorized_keys \
  --interface eth0 --network dhcp

nokvm-reinstall target verify --root /mnt/target
nokvm-reinstall target finalize --distro debian13 --root /mnt/target \
  --disk /dev/vda # Add --efi if already mounted EFI System Partition.
nokvm-reinstall target verify --root /mnt/target
```

`bootstrap` and `finalize` require typing exact commands on a real tty, and
never auto-select a disk. Both intentionally stop short of reboot. This is not
a full one-button replacement for the native installer.

## Proxmox VE 9 (run on booted Debian 13; not in RAM rescue)

```shell
sudo ./bin/nokvm-reinstall proxmox check
sudo ./bin/nokvm-reinstall proxmox prepare-kernel
# Review kernel/GRUB, reboot manually, reconnect, verify uname -r ends -pve.
sudo ./bin/nokvm-reinstall proxmox install
sudo ./bin/nokvm-reinstall proxmox verify
sudo ./bin/nokvm-reinstall proxmox bridge-plan \
  --interface eno1 --address 192.0.2.10/24 --gateway 192.0.2.1
```

Do **not** blindly apply the bridge plan remotely. It intentionally does not
change the active interface or reload networking.

## Experimental entry methods

```shell
sudo ./bin/nokvm-reinstall entry kexec check
sudo ./bin/nokvm-reinstall entry kexec load
sudo ./bin/nokvm-reinstall entry kexec unload
# EXECUTE is available only with explicit experimental opt-in and typed gates.

sudo ./bin/nokvm-reinstall entry takeover check
sudo ./bin/nokvm-reinstall entry takeover simulate
# Isolated simulator is the safe default; live backend requires separate,
# explicitly acknowledged research-only commands (see below).
```

The sandbox simulation runs inside private Linux namespaces. A separate
`live-prepare` / `live-execute` backend exists only for disposable OOB-equipped
VMs and is NOT a portable substitute for native installers.

## Experimental multi-distro extension

A separately pinned DNF runtime is required for RPM targets. First verify the
publisher and digest of an official `almalinux:9` or `rockylinux:9` OCI image,
then export without starting the container:

```bash
./tools/build-rpm-runtime.sh \
  --distro almalinux9 \
  --image 'quay.io/almalinuxorg/almalinux:9@sha256:<VERIFIED-64-HEX-DIGEST>' \
  --output /root/almalinux9-runtime.tar
# Save the SHA256 printed by the builder.

./bin/nokvm-reinstall rescue prepare --ssh-key /root/operator.pub \
  --network dhcp --rpm-runtime /root/almalinux9-runtime.tar \
  --rpm-runtime-sha256 '<EXPORTED-TAR-SHA256>' \
  --rpm-runtime-distro almalinux9
```

The Alpine RAM image must be built before rebooting the host. After entering
Rescue and mounting a manually created ext4 partition at `/mnt/target`:

```bash
nokvm-reinstall target plan --distro almalinux9
nokvm-reinstall target bootstrap --distro almalinux9 \
  --root /mnt/target --hostname node.example \
  --ssh-key /root/.ssh/authorized_keys --interface eth0 --network dhcp
nokvm-reinstall target verify --root /mnt/target
nokvm-reinstall target finalize --distro almalinux9 \
  --root /mnt/target --disk /dev/vda
```

Every bootstrap/finalize step needs a typed confirmation. `/dev/vda` is a VM
**example**, not a safe assumption on a real host. EFI requires a previously
created FAT ESP mounted at `/mnt/target/boot/efi` and `--efi`.

## Proxmox guarded bridge switch (Debian 13 after Proxmox conversion)

```bash
./bin/nokvm-reinstall proxmox bridge-plan \
  --interface eno1 --address 192.0.2.10/24 --gateway 192.0.2.1
# Inspect /var/lib/nokvm-reinstall/proxmox/interfaces.proposed
./bin/nokvm-reinstall proxmox bridge-apply --timeout 180
# Log in again from a NEW SSH connection
./bin/nokvm-reinstall proxmox bridge-confirm
# If needed: ./bin/nokvm-reinstall proxmox bridge-rollback
```

A rollback service is scheduled **before** modifying the network. It cannot
recover from a broken bootloader, operating system or physical network.
Complex interface definitions or off-link gateways are not auto-supported.

## Real-QEMU acceptance tests (optional, never attached to host disks)

After preparing a DHCP-mode RAM rescue on a disposable test host:

```bash
tests/qemu-rescue-ssh.sh /path/to/private_ssh_key
NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK \
  tests/qemu-install-e2e.sh debian13 /path/to/private_ssh_key
```

The full E2E script generates a new temporary qcow2, formats only the guest's
`/dev/vda`, and attempts SSH into the newly installed OS. It syncs and
unmounts that filesystem before stopping the installer VM. Stopping QEMU
earlier leaves GRUB's boot image on the disk and the ext4 files in the guest
page cache, so the next boot stops at the `grub>` prompt. Run the script
separately for each target before trusting that adapter. Debian 13 BIOS is
the only target with a recorded first-boot pass. `NOKVM_FIRMWARE=uefi` boots
the rescue from an OVMF ESP and installs a GPT disk; the physical test host
has no EFI firmware, so UEFI evidence is QEMU-only.

A static-IP image must be a side build so it does not replace the host GRUB
entry:

```bash
NOKVM_RESCUE_WORK=/root/nokvm-rescue-static \
NOKVM_RESCUE_BOOT=/root/nokvm-rescue-static-boot \
  sudo ./bin/nokvm-reinstall rescue prepare --ssh-key /root/operator.pub \
  --network static --address 10.0.2.15/24 --gateway 10.0.2.2 --dns 1.1.1.1
tests/qemu-rescue-static.sh /path/to/private_ssh_key
NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK \
  tests/qemu-failure.sh /path/to/private_ssh_key
```

`tests/qemu-failure.sh` checks a bad `boot.sha256`, a 256 MiB RAM boot, a
finalize aimed at the wrong virtual disk, and that a GRUB `next_entry` on a
disposable image is consumed after one boot.

## Live takeover — DANGEROUS, unsupported on production

```bash
./bin/nokvm-reinstall entry takeover live-check
./bin/nokvm-reinstall entry takeover live-prepare --oob-confirmed
# Connect from an independent SSH session to TCP/2222 and run:
# touch /ssh-confirmed
NOKVM_ENABLE_LIVE_TAKEOVER=I_ACCEPT_UNRECOVERABLE_PID1_FAILURE \
  ./bin/nokvm-reinstall entry takeover live-execute \
  --experimental-live --oob-confirmed
```

The final command can permanently disconnect you, fail to re-exec systemd, or
panic. **Only on a disposable VM with independently verified out-of-band
recovery**, never as the default entry method.
