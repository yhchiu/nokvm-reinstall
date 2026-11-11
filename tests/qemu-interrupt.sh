#!/usr/bin/env bash
# Kill a Debian installer before bootstrap finishes, then prove that disk does
# not boot. A later full install must use a new disk (qemu-install-e2e.sh).
# Opt-in. Disposable qcow2 only. Never attach a host disk.
set -Eeuo pipefail
umask 077
KEY=${1:-}
BOOT=${NOKVM_BOOT_DIR:-/boot/nokvm-rescue}
WORK=${NOKVM_WORK_DIR:-/root/nokvm-rescue}
PORT=${NOKVM_QEMU_PORT:-22227}
[[ ${NOKVM_RUN_QEMU_E2E:-} == 'YES_ON_EPHEMERAL_DISK' ]] || {
  echo 'Set NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK to opt in' >&2
  exit 2
}
[[ -f $KEY && -s $BOOT/vmlinuz-lts && -s $BOOT/initramfs-rescue.gz && -f $WORK/state ]] || {
  echo 'Usage: tests/qemu-interrupt.sh /path/to/PRIVATE_KEY (after rescue prepare)' >&2
  exit 2
}
# shellcheck disable=SC1090
source "$WORK/state"
[[ ${mode:-} == dhcp && ${mac:-} =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || {
  echo 'Staged rescue must be DHCP and have a valid MAC' >&2
  exit 2
}
for cmd in qemu-system-x86_64 qemu-img ssh; do
  command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }
done

TMP=$(mktemp -d)
PID=
DISK=$TMP/interrupted.qcow2
cleanup() {
  if [[ -n ${PID:-} ]]; then kill "$PID" 2>/dev/null || :; wait "$PID" 2>/dev/null || :; fi
  rm -rf "$TMP"
}
trap cleanup EXIT
qemu-img create -f qcow2 "$DISK" 12G >/dev/null
printf '[127.0.0.1]:%s %s\n' "$PORT" "$(cat "$WORK/rescue-hostkey.pub")" > "$TMP/known_hosts"
qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-4096}" -nographic -no-reboot \
  -kernel "$BOOT/vmlinuz-lts" -initrd "$BOOT/initramfs-rescue.gz" \
  -append 'console=ttyS0 rdinit=/init' \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
  -device "e1000,netdev=n0,mac=$mac" \
  -drive "file=$DISK,if=virtio,format=qcow2" >"$TMP/rescue.log" 2>&1 &
PID=$!
ssh_vm() {
  ssh -n -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$TMP/known_hosts" -o ConnectTimeout=3 root@127.0.0.1 "$@"
}
for _ in $(seq 1 120); do
  if ssh_vm true >/dev/null 2>&1; then break; fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'Rescue SSH never started' >&2; exit 1; fi
  sleep 2
done
ssh_vm true >/dev/null 2>&1 || { echo 'Rescue SSH never started' >&2; exit 1; }
ssh_vm "printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf"
ssh_vm 'test -b /dev/vda && ! lsblk -no MOUNTPOINT /dev/vda | grep -q / &&
  parted -s /dev/vda mklabel msdos mkpart primary ext4 1MiB 100% &&
  mkfs.ext4 -F /dev/vda1 && mkdir -p /mnt/target && mount /dev/vda1 /mnt/target'
IFACE=$(ssh_vm "ip -4 route show default | awk '{for(i=1;i<=NF;i++)if(\$i==\"dev\")print \$(i+1)}'")
[[ $IFACE =~ ^[a-zA-Z0-9_.:-]{1,15}$ ]] || { echo "Invalid QEMU NIC: $IFACE" >&2; exit 1; }
# Bootstrap blocks until it finishes. Run it in the background and kill the
# VM while debootstrap is still running. The rescue has no pgrep.
ssh -n -tt -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o "UserKnownHostsFile=$TMP/known_hosts" root@127.0.0.1 \
  "printf 'BOOTSTRAP debian13 /dev/vda1\n' | nokvm-reinstall target bootstrap --distro debian13 --root /mnt/target --hostname vm-interrupt.example --interface $IFACE --mac $mac --network dhcp --ssh-key /root/.ssh/authorized_keys" \
  >"$TMP/bootstrap.log" 2>&1 &
BOOT_SSH=$!
seen=0
for _ in $(seq 1 90); do
  if ! kill -0 "$BOOT_SSH" 2>/dev/null; then
    echo 'Bootstrap finished before the interrupt' >&2
    cat "$TMP/bootstrap.log" >&2
    exit 1
  fi
  if ssh_vm 'grep -a -q debootstrap /proc/[0-9]*/cmdline'; then
    seen=1
    break
  fi
  sleep 2
done
[[ $seen -eq 1 ]] || { echo 'debootstrap did not start' >&2; cat "$TMP/bootstrap.log" >&2; exit 1; }
kill "$PID" 2>/dev/null || :
wait "$PID" 2>/dev/null || :
PID=
kill "$BOOT_SSH" 2>/dev/null || :
wait "$BOOT_SSH" 2>/dev/null || :
# The partial disk must not accept SSH as an installed system.
qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-4096}" -nographic -no-reboot -boot order=c \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
  -device "e1000,netdev=n0,mac=$mac" \
  -drive "file=$DISK,if=virtio,format=qcow2" >"$TMP/partial.log" 2>&1 &
PID=$!
booted=0
for _ in $(seq 1 30); do
  if ssh -n -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 \
      root@127.0.0.1 true >/dev/null 2>&1; then
    booted=1
    break
  fi
  if ! kill -0 "$PID" 2>/dev/null; then break; fi
  sleep 2
done
if [[ $booted -eq 1 ]]; then
  echo 'Interrupted disk accepted SSH; it was treated as a successful install' >&2
  exit 1
fi
kill "$PID" 2>/dev/null || :
wait "$PID" 2>/dev/null || :
PID=
echo INTERRUPT_NOT_INSTALLED
