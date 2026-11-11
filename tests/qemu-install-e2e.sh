#!/usr/bin/env bash
# Destructive E2E test restricted to a NEW TEMPORARY QEMU qcow2 disk.
# NOT for a host physical disk or an existing VM image.
# NOKVM_FIRMWARE=bios (default) or uefi. UEFI boots the rescue from an OVMF
# ESP so /sys/firmware/efi exists; -kernel BIOS boot cannot install EFI GRUB.
set -Eeuo pipefail
umask 077
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TARGET=${1:-}
KEY=${2:-}
case $TARGET in debian13|ubuntu2404|almalinux9|rocky9) ;; *) echo 'Usage: tests/qemu-install-e2e.sh {debian13|ubuntu2404|almalinux9|rocky9} /path/to/private_key' >&2; exit 2;; esac
case $TARGET in
  debian13) DNS_HOST=deb.debian.org; MIRROR_URL=https://deb.debian.org/debian/;;
  ubuntu2404) DNS_HOST=archive.ubuntu.com; MIRROR_URL=https://archive.ubuntu.com/ubuntu/;;
  almalinux9) DNS_HOST=repo.almalinux.org; MIRROR_URL=https://repo.almalinux.org/almalinux/;;
  rocky9) DNS_HOST=dl.rockylinux.org; MIRROR_URL=https://dl.rockylinux.org/pub/rocky/;;
esac
FIRMWARE=${NOKVM_FIRMWARE:-bios}
case $FIRMWARE in bios|uefi) ;; *) echo 'NOKVM_FIRMWARE must be bios or uefi' >&2; exit 2;; esac
[[ ${NOKVM_RUN_QEMU_E2E:-} == 'YES_ON_EPHEMERAL_DISK' ]] || {
  echo 'Set NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK to opt in' >&2; exit 2;
}
BOOT=${NOKVM_BOOT_DIR:-/boot/nokvm-rescue}
WORK=${NOKVM_WORK_DIR:-/root/nokvm-rescue}
PORT=${NOKVM_QEMU_PORT:-22222}
[[ -s $BOOT/vmlinuz-lts && -s $BOOT/initramfs-rescue.gz && -f $KEY ]] || { echo 'Prepare DHCP RAM rescue and supply SSH private key' >&2; exit 2; }
for cmd in qemu-system-x86_64 qemu-img ssh ssh-keyscan; do command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }; done
# shellcheck disable=SC1090
source "$WORK/state"
[[ ${mode:-} == dhcp && ${mac:-} =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || { echo 'Staged rescue must be DHCP and have valid MAC' >&2; exit 2; }
[[ -s $WORK/rescue-hostkey.pub ]] || { echo 'Missing staged SSH host key' >&2; exit 2; }
(cd "$BOOT" && sha256sum -c "$WORK/boot.sha256")
TMP=$(mktemp -d)
PID=
DISK=
ESP_LOOP=
OVMF_CODE=
cleanup() {
  if [[ -n $PID ]]; then kill "$PID" 2>/dev/null || :; wait "$PID" 2>/dev/null || :; fi
  if [[ -n ${TMP:-} && -d $TMP/esp ]]; then umount "$TMP/esp" 2>/dev/null || :; fi
  if [[ -n $ESP_LOOP ]]; then losetup -d "$ESP_LOOP" 2>/dev/null || :; fi
  if [[ ${NOKVM_KEEP_DISK:-} == 1 ]]; then
    mkdir -p /root/nokvm-e2e-keep
    cp -a "$TMP/qemu.log" /root/nokvm-e2e-keep/qemu.log 2>/dev/null || :
    if [[ -n $DISK && -f $DISK ]]; then mv "$DISK" /root/nokvm-e2e-keep/test-only.qcow2; fi
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
DISK=$TMP/test-only.qcow2
qemu-img create -f qcow2 "$DISK" 12G >/dev/null
printf '[127.0.0.1]:%s %s\n' "$PORT" "$(cat "$WORK/rescue-hostkey.pub")" > "$TMP/known_hosts"
ssh_vm() {
  local opt=()
  if [[ ${1:-} == -tt ]]; then opt=(-tt); shift; fi
  ssh "${opt[@]}" -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$TMP/known_hosts" -o ConnectTimeout=3 root@127.0.0.1 "$@"
}
wait_ssh() {
  local n
  for n in $(seq 1 120); do
    if ssh_vm true >/dev/null 2>&1; then return 0; fi
    if ! kill -0 "$PID" 2>/dev/null; then tail -80 "$TMP/qemu.log" >&2; return 1; fi
    sleep 2
  done
  tail -80 "$TMP/qemu.log" >&2
  return 1
}
find_ovmf() {
  local code vars
  OVMF_CODE=
  for code in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/ovmf/OVMF_CODE.fd; do
    [[ -f $code ]] || continue
    OVMF_CODE=$code
    break
  done
  [[ -n $OVMF_CODE ]] || { echo 'OVMF code firmware not found' >&2; exit 1; }
  case $OVMF_CODE in
    *_4M.fd) vars=${OVMF_CODE%_CODE_4M.fd}_VARS_4M.fd;;
    *) vars=${OVMF_CODE%_CODE.fd}_VARS.fd;;
  esac
  [[ -f $vars ]] || { echo "OVMF vars not found: $vars" >&2; exit 1; }
  cp -a "$vars" "$TMP/ovmf_vars.fd"
}
build_esp() {
  local size
  command -v grub-mkimage >/dev/null || { echo 'grub-mkimage is required for UEFI rescue boot' >&2; exit 1; }
  command -v mkfs.vfat >/dev/null || { echo 'mkfs.vfat is required for UEFI rescue boot' >&2; exit 1; }
  command -v parted >/dev/null || { echo 'parted is required for UEFI rescue boot' >&2; exit 1; }
  [[ -d /usr/lib/grub/x86_64-efi ]] || { echo 'Install grub-efi-amd64-bin for UEFI rescue boot' >&2; exit 1; }
  ESP=$TMP/rescue-esp.img
  # Debian rescue is about 170 MiB. An RPM runtime rescue is about 240 MiB,
  # so the ESP must be larger than the old 128 MiB image.
  truncate -s 512M "$ESP"
  parted -s "$ESP" mklabel gpt mkpart ESP fat32 1MiB 100% set 1 esp on
  ESP_LOOP=$(losetup -fP --show "$ESP")
  size=$(blockdev --getsize64 "$ESP_LOOP")
  expected=$(stat -c '%s' "$ESP")
  # The loop must be this test image. A host disk is hundreds of gigabytes.
  if [[ $size != "$expected" || $size -gt 1073741824 ]]; then echo 'Refusing unexpected loop device for the rescue ESP' >&2; exit 1; fi
  mkfs.vfat -F 32 "${ESP_LOOP}p1"
  mkdir -p "$TMP/esp"
  mount "${ESP_LOOP}p1" "$TMP/esp"
  mkdir -p "$TMP/esp/EFI/BOOT" "$TMP/esp/boot"
  cp -a "$BOOT/vmlinuz-lts" "$TMP/esp/boot/vmlinuz"
  cp -a "$BOOT/initramfs-rescue.gz" "$TMP/esp/boot/initramfs"
  cat > "$TMP/efi-embedded.cfg" << 'EOF'
search --file --set=root /boot/vmlinuz
linux ($root)/boot/vmlinuz console=ttyS0 rdinit=/init
initrd ($root)/boot/initramfs
boot
EOF
  grub-mkimage -O x86_64-efi -p /EFI/BOOT -d /usr/lib/grub/x86_64-efi -c "$TMP/efi-embedded.cfg" \
    -o "$TMP/esp/EFI/BOOT/BOOTX64.EFI" \
    part_gpt fat search search_fs_file linux boot
  sync
  umount "$TMP/esp"
  losetup -d "$ESP_LOOP"
  ESP_LOOP=
}
net_args() {
  printf '%s\n' \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
    -device "e1000,netdev=n0,mac=$mac"
}
start_rescue() {
  if [[ $FIRMWARE == bios ]]; then
    # shellcheck disable=SC2046
    qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-4096}" -nographic -no-reboot -kernel "$BOOT/vmlinuz-lts" \
      -initrd "$BOOT/initramfs-rescue.gz" -append 'console=ttyS0 rdinit=/init' \
      $(net_args) \
      -drive "file=$DISK,if=virtio,format=qcow2" >"$TMP/qemu.log" 2>&1 &
  else
    find_ovmf
    build_esp
    # Target disk is attached first so the guest sees it as /dev/vda.
    # bootindex is a device property; QEMU 7.2 rejects it on -drive.
    # shellcheck disable=SC2046
    qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-4096}" -nographic -no-reboot \
      -drive "if=pflash,format=raw,unit=0,readonly=on,file=$OVMF_CODE" \
      -drive "if=pflash,format=raw,unit=1,file=$TMP/ovmf_vars.fd" \
      $(net_args) \
      -drive "file=$DISK,if=none,id=target,format=qcow2" \
      -device "virtio-blk-pci,drive=target,bootindex=1" \
      -drive "file=$ESP,if=none,id=esp,format=raw" \
      -device "virtio-blk-pci,drive=esp,bootindex=0" >"$TMP/qemu.log" 2>&1 &
  fi
  PID=$!
}
start_installed() {
  # EL9 touches /.autorelabel and reboots before SSH starts. -no-reboot would
  # exit QEMU at that point and the test would treat a good install as failed.
  if [[ $FIRMWARE == bios ]]; then
    # shellcheck disable=SC2046
    qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-4096}" -nographic -boot order=c \
      $(net_args) \
      -drive "file=$DISK,if=virtio,format=qcow2" >"$TMP/qemu.log" 2>&1 &
  else
    # shellcheck disable=SC2046
    qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-4096}" -nographic \
      -drive "if=pflash,format=raw,unit=0,readonly=on,file=$OVMF_CODE" \
      -drive "if=pflash,format=raw,unit=1,file=$TMP/ovmf_vars.fd" \
      $(net_args) \
      -drive "file=$DISK,if=none,id=target,format=qcow2" \
      -device "virtio-blk-pci,drive=target,bootindex=0" >"$TMP/qemu.log" 2>&1 &
  fi
  PID=$!
}
start_rescue
wait_ssh
# QEMU user-net DNS (10.0.2.3) drops lookups once apt fetches in parallel.
# Public resolvers are reachable through slirp NAT; the rescue copies this
# file into the target before apt runs.
MIRROR_OUT=$(ssh_vm "printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf; echo RESCUE_RESOLV; cat /etc/resolv.conf; wget -q -O /dev/null --timeout=20 ${MIRROR_URL} && echo MIRROR_OK || echo MIRROR_FAIL")
printf '%s\n' "$MIRROR_OUT"
grep -q 'MIRROR_OK' <<< "$MIRROR_OUT" || { echo 'Mirror probe failed' >&2; exit 1; }
# Rescue prepare freezes installer scripts inside the initramfs. Copy the
# current tree over them so this run tests the scripts in the repository.
scp -P "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o "UserKnownHostsFile=$TMP/known_hosts" \
  "$ROOT/targets/installer.sh" "$ROOT/targets/rpm.sh" \
  root@127.0.0.1:/usr/local/lib/nokvm/targets/
ssh_vm 'chmod 755 /usr/local/lib/nokvm/targets/installer.sh'
echo SCRIPT_OVERLAY_OK
# All destructive operations below execute INSIDE the isolated VM on /dev/vda.
# The only install target is the qcow2 created above. A UEFI rescue ESP, when
# present, is a second virtio disk and is not formatted by these commands.
if [[ $FIRMWARE == bios ]]; then
  ssh_vm 'test -b /dev/vda && ! lsblk -no MOUNTPOINT /dev/vda | grep -q / && \
    parted -s /dev/vda mklabel msdos mkpart primary ext4 1MiB 100% && \
    mkfs.ext4 -F -O ^orphan_file,^metadata_csum_seed /dev/vda1 && mkdir -p /mnt/target && mount /dev/vda1 /mnt/target'
else
  ssh_vm 'set -e
    test -d /sys/firmware/efi
    test -b /dev/vda
    ! lsblk -no MOUNTPOINT /dev/vda | grep -q /
    parted -s /dev/vda mklabel gpt mkpart ESP fat32 1MiB 513MiB set 1 esp on mkpart ROOT ext4 513MiB 100%
    mkfs.vfat -F 32 /dev/vda1
    mkfs.ext4 -F -O ^orphan_file,^metadata_csum_seed /dev/vda2
    mkdir -p /mnt/target
    mount /dev/vda2 /mnt/target
    echo EFI_RESCUE_OK'
fi
IFACE=$(ssh_vm "ip -4 route show default | awk '{for(i=1;i<=NF;i++)if(\$i==\"dev\")print \$(i+1)}'")
[[ $IFACE =~ ^[a-zA-Z0-9_.:-]{1,15}$ ]] || { echo "Invalid QEMU NIC: $IFACE" >&2; exit 1; }
ROOT_PART=$(ssh_vm 'findmnt -rn -M /mnt/target -o SOURCE')
[[ $ROOT_PART == /dev/vda1 || $ROOT_PART == /dev/vda2 ]] || { echo "Unexpected root partition: $ROOT_PART" >&2; exit 1; }
COMMON="--distro $TARGET --root /mnt/target"
EFI_FLAG=
if [[ $FIRMWARE == uefi ]]; then EFI_FLAG=--efi; fi
BOOTSTRAP="nokvm-reinstall target bootstrap $COMMON --hostname vm-e2e.example --interface $IFACE --mac $mac --network dhcp --ssh-key /root/.ssh/authorized_keys"
# Forced PTY supplies the typed disk-confirmation prompts, but only to a new,
# disposable disk in QEMU; no host block devices are exposed to the guest.
printf 'BOOTSTRAP %s %s\n' "$TARGET" "$ROOT_PART" | ssh_vm -tt "$BOOTSTRAP"
# The ESP is mounted only after the empty-volume check. Bootstrap creates /boot.
if [[ $FIRMWARE == uefi ]]; then
  ssh_vm 'mkdir -p /mnt/target/boot/efi && mount /dev/vda1 /mnt/target/boot/efi'
fi
printf 'INSTALL-GRUB /dev/vda\n' | ssh_vm -tt "nokvm-reinstall target finalize $COMMON --disk /dev/vda $EFI_FLAG"
ssh_vm "nokvm-reinstall target verify --root /mnt/target"
ssh_vm 'echo BOOT_ENTRY; cat /mnt/target/boot/loader/entries/*.conf 2>/dev/null || true; echo GRUB_MARKERS; grep -E "blscfg|timeout|terminal|menuentry" /mnt/target/boot/grub2/grub.cfg || true'
# The installer VM is terminated below. GRUB's boot image is written to the
# raw embedding area, but ext4 files can still sit in the guest page cache.
# Killing QEMU without a flush boots GRUB and then drops to the prompt
# because grub.cfg never reached the disk image.
# Child mounts (proc, dev, an os-prober mount) make the parent busy.
# umount -R drops those and the target itself, after the guest has synced.
ssh_vm 'sync && umount -R /mnt/target && sync'
kill "$PID" 2>/dev/null || :; wait "$PID" 2>/dev/null || :; PID=
# Second boot from the disposable disk, not the rescue kernel.
start_installed
# The installed system has a DIFFERENT host key. This is a disposable VM,
# so keyscan is only used for this local acceptance test, never production.
: > "$TMP/known_hosts"
for n in $(seq 1 360); do
  if ssh-keyscan -p "$PORT" -T 2 -t ed25519 127.0.0.1 > "$TMP/known_hosts" 2>/dev/null &&
     [[ -s $TMP/known_hosts ]] && ssh_vm "set -e; cat /etc/os-release; ip -4 route; systemctl is-active ssh || systemctl is-active sshd; getent ahostsv4 ${DNS_HOST} >/dev/null; echo DNS_OK" > "$TMP/installed.out" 2>/dev/null &&
     grep -qx 'DNS_OK' "$TMP/installed.out"; then
      cat "$TMP/installed.out"
      echo "QEMU full-install E2E PASS: $TARGET $FIRMWARE"
      exit 0
  fi
  if ! kill -0 "$PID" 2>/dev/null; then tail -80 "$TMP/qemu.log" >&2; exit 1; fi
  sleep 2
done
cat "$TMP/qemu.log" >&2
echo "QEMU full-install E2E FAILED: $TARGET $FIRMWARE" >&2
exit 1
