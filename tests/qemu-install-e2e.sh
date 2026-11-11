#!/usr/bin/env bash
# Destructive E2E test restricted to a NEW TEMPORARY QEMU qcow2 disk.
# NOT for a host physical disk or an existing VM image.
set -Eeuo pipefail
umask 077
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TARGET=${1:-}
KEY=${2:-}
case $TARGET in debian13|ubuntu2404|almalinux9|rocky9) ;; *) echo 'Usage: tests/qemu-install-e2e.sh {debian13|ubuntu2404|almalinux9|rocky9} /path/to/private_key' >&2; exit 2;; esac
case $TARGET in
  debian13) DNS_HOST=deb.debian.org;;
  ubuntu2404) DNS_HOST=archive.ubuntu.com;;
  almalinux9) DNS_HOST=repo.almalinux.org;;
  rocky9) DNS_HOST=dl.rockylinux.org;;
esac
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
cleanup() {
  if [[ -n $PID ]]; then kill "$PID" 2>/dev/null || :; wait "$PID" 2>/dev/null || :; fi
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
qemu-system-x86_64 -m 4096 -nographic -no-reboot -kernel "$BOOT/vmlinuz-lts" \
  -initrd "$BOOT/initramfs-rescue.gz" -append 'console=ttyS0 rdinit=/init' \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
  -device "e1000,netdev=n0,mac=$mac" \
  -drive "file=$DISK,if=virtio,format=qcow2" >"$TMP/qemu.log" 2>&1 &
PID=$!
wait_ssh
# QEMU user-net DNS (10.0.2.3) drops lookups once apt fetches in parallel.
# Public resolvers are reachable through slirp NAT; the rescue copies this
# file into the target before apt runs.
ssh_vm 'printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf; echo RESCUE_RESOLV; cat /etc/resolv.conf; wget -q -O /dev/null --timeout=20 https://deb.debian.org/debian/ && echo MIRROR_OK || echo MIRROR_FAIL'
# All destructive operations below execute INSIDE the isolated VM on /dev/vda.
# The only attached disk is the file created above with qemu-img.
ssh_vm 'test -b /dev/vda && ! lsblk -no MOUNTPOINT /dev/vda | grep -q / && \
  parted -s /dev/vda mklabel msdos mkpart primary ext4 1MiB 100% && \
  mkfs.ext4 -F /dev/vda1 && mkdir -p /mnt/target && mount /dev/vda1 /mnt/target'
IFACE=$(ssh_vm "ip -4 route show default | awk '{for(i=1;i<=NF;i++)if(\$i==\"dev\")print \$(i+1)}'")
[[ $IFACE =~ ^[a-zA-Z0-9_.:-]{1,15}$ ]] || { echo "Invalid QEMU NIC: $IFACE" >&2; exit 1; }
COMMON="--distro $TARGET --root /mnt/target"
BOOTSTRAP="nokvm-reinstall target bootstrap $COMMON --hostname vm-e2e.example --interface $IFACE --mac $mac --network dhcp --ssh-key /root/.ssh/authorized_keys"
# Forced PTY supplies the typed disk-confirmation prompts, but only to a new,
# disposable disk in QEMU; no host block devices are exposed to the guest.
printf 'BOOTSTRAP %s /dev/vda1\n' "$TARGET" | ssh_vm -tt "$BOOTSTRAP"
printf 'INSTALL-GRUB /dev/vda\n' | ssh_vm -tt "nokvm-reinstall target finalize $COMMON --disk /dev/vda"
ssh_vm "nokvm-reinstall target verify --root /mnt/target"
# The installer VM is terminated below. GRUB's boot image is written to the
# raw embedding area, but ext4 files can still sit in the guest page cache.
# Killing QEMU without a flush boots GRUB and then drops to the prompt
# because grub.cfg never reached the disk image.
ssh_vm 'sync && umount /mnt/target && sync'
kill "$PID" 2>/dev/null || :; wait "$PID" 2>/dev/null || :; PID=
# Second boot from the disposable disk, not the rescue kernel.
qemu-system-x86_64 -m 4096 -nographic -no-reboot -boot order=c \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
  -device "e1000,netdev=n0,mac=$mac" \
  -drive "file=$DISK,if=virtio,format=qcow2" >"$TMP/qemu.log" 2>&1 &
PID=$!
# The installed system has a DIFFERENT host key. This is a disposable VM,
# so keyscan is only used for this local acceptance test, never production.
: > "$TMP/known_hosts"
for n in $(seq 1 120); do
  if ssh-keyscan -p "$PORT" -T 2 -t ed25519 127.0.0.1 > "$TMP/known_hosts" 2>/dev/null &&
     [[ -s $TMP/known_hosts ]] && ssh_vm "set -e; cat /etc/os-release; ip -4 route; systemctl is-active ssh || systemctl is-active sshd; getent ahostsv4 ${DNS_HOST} >/dev/null; echo DNS_OK" > "$TMP/installed.out" 2>/dev/null &&
     grep -qx 'DNS_OK' "$TMP/installed.out"; then
      cat "$TMP/installed.out"
      echo "QEMU full-install E2E PASS: $TARGET"
      exit 0
  fi
  if ! kill -0 "$PID" 2>/dev/null; then tail -80 "$TMP/qemu.log" >&2; exit 1; fi
  sleep 2
done
cat "$TMP/qemu.log" >&2
echo "QEMU full-install E2E FAILED: $TARGET" >&2
exit 1
