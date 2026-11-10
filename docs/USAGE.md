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
# Never runs a live PID1 takeover.
```

No `takeover execute` command exists. The simulation runs only inside private
Linux namespaces.
