#!/usr/bin/env bash
# Live PID 1 takeover inside a disposable VM.
# Run once for a Debian 13 disk and once for an Ubuntu 24.04 disk.
# The source qcow2 is copied and is not opened by QEMU. After PID 1 is
# replaced, SIGTERM must reboot back to that installed system.
set -Eeuo pipefail
umask 077
SRC=${1:-}
KEY=${2:-}
ROOTFS=${3:-/root/nokvm-rescue/rootfs}
PORT=${NOKVM_QEMU_PORT:-22230}
SECOND=${NOKVM_QEMU_SECOND_PORT:-22231}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[[ ${NOKVM_RUN_QEMU_E2E:-} == 'YES_ON_EPHEMERAL_DISK' ]] || {
  echo 'Set NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK to opt in' >&2
  exit 2
}
[[ -f $SRC && -f $KEY && -x $ROOTFS/bin/busybox && -x $ROOTFS/usr/sbin/sshd ]] || {
  echo 'Usage: tests/qemu-takeover-live.sh SOURCE.qcow2 PRIVATE_KEY [ROOTFS]' >&2
  exit 2
}
[[ $SRC != /dev/* ]] || { echo 'Refusing a host block device' >&2; exit 2; }
for cmd in qemu-system-x86_64 qemu-img ssh; do
  command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }
done
TMP=$(mktemp -d)
PID=
cleanup() {
  local rc=$?
  if [[ -n ${PID:-} ]]; then kill "$PID" 2>/dev/null || :; wait "$PID" 2>/dev/null || :; fi
  if [[ $rc -ne 0 && -d ${TMP:-} ]]; then
    mkdir -p /root/nokvm-takeover-debug
    cp -a "$TMP/." /root/nokvm-takeover-debug/ || :
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
SRC_STAT=$(stat -c '%Y %s' "$SRC")
cp -a --sparse=always "$SRC" "$TMP/guest.qcow2"
qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-8192}" -nographic \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22,hostfwd=tcp:127.0.0.1:$SECOND-:2222" \
  -device "e1000,netdev=n0,mac=${NOKVM_QEMU_MAC:-52:54:00:12:34:56}" \
  -drive "file=$TMP/guest.qcow2,if=virtio,format=qcow2" >"$TMP/qemu.log" 2>&1 &
PID=$!
ssh_vm() {
  ssh -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$TMP/os_known" -o ConnectTimeout=8 root@127.0.0.1 "$@"
}
ssh_tty() {
  ssh -tt -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$TMP/os_known" -o ConnectTimeout=8 root@127.0.0.1 "$@"
}
for _ in $(seq 1 120); do
  if ssh_vm true >/dev/null 2>&1; then break; fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'Debian SSH never started' >&2; exit 1; fi
  sleep 2
done
ssh_vm true >/dev/null 2>&1 || { echo 'Debian SSH never started' >&2; exit 1; }
echo OS_SSH_OK
ssh_vm 'uname -r; ps -p 1 -o comm=; systemctl --version | head -n 1; grep ^PRETTY_NAME= /etc/os-release' | tee "$TMP/before.txt"
ssh_vm "printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf"
ssh_vm 'export DEBIAN_FRONTEND=noninteractive; apt-get -o Acquire::ForceIPv4=true update; apt-get -o Acquire::ForceIPv4=true install -y gcc libc6-dev binutils'
tar -C "$ROOT" --exclude .git -czf - . | ssh_vm 'mkdir -p /root/nokvm-reinstall && tar -C /root/nokvm-reinstall -xzf -'
ssh_vm 'mkdir -p /root/nokvm-rescue'
tar -C "$(dirname "$ROOTFS")" -czf - "$(basename "$ROOTFS")" | ssh_vm 'tar -C /root/nokvm-rescue -xzf -'
ssh_vm 'test -x /root/nokvm-rescue/rootfs/bin/busybox && test -x /root/nokvm-rescue/rootfs/usr/sbin/sshd'
ssh_vm '/root/nokvm-reinstall/bin/nokvm-reinstall entry takeover simulate --rootfs /root/nokvm-rescue/rootfs' | tee "$TMP/simulate.txt"
grep -q 'PoC OK' "$TMP/simulate.txt"
echo TAKEOVER_VM_SANDBOX_OK
ssh_vm '/root/nokvm-reinstall/bin/nokvm-reinstall entry takeover live-prepare --oob-confirmed'
echo TAKEOVER_PREPARED
# The secondary sshd is the rescue sshd, reached through the second hostfwd.
rescue_pub=${NOKVM_RESCUE_HOSTKEY:-/root/nokvm-rescue/rescue-hostkey.pub}
printf '[127.0.0.1]:%s %s\n' "$SECOND" "$(cat "$rescue_pub")" > "$TMP/rescue_known"
ssh -p "$SECOND" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o "UserKnownHostsFile=$TMP/rescue_known" -o ConnectTimeout=8 \
  root@127.0.0.1 'touch /ssh-confirmed'
echo TAKEOVER_SECOND_SSH_OK
set +e
printf 'I ACCEPT POSSIBLE KERNEL PANIC\nREPLACE LIVE PID1 NOW\n' | ssh_tty \
  "NOKVM_ENABLE_LIVE_TAKEOVER=I_ACCEPT_UNRECOVERABLE_PID1_FAILURE /root/nokvm-reinstall/bin/nokvm-reinstall entry takeover live-execute --experimental-live --oob-confirmed" \
  >"$TMP/execute.log" 2>&1
set -e
echo TAKEOVER_LIVE_ATTEMPTED
echo '--- execute log ---'
cat "$TMP/execute.log" || true
sleep 3
if ssh -p "$SECOND" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$TMP/rescue_known" -o ConnectTimeout=8 \
    root@127.0.0.1 'echo COMM; cat /proc/1/comm; echo CMDLINE; tr "\0" " " </proc/1/cmdline; echo; uname -r' >"$TMP/after.txt" 2>&1; then
  echo TAKEOVER_LIVE_SSH_OK
  cat "$TMP/after.txt"
else
  echo TAKEOVER_LIVE_NO_SECONDARY_SSH
  exit 1
fi
grep -q 'nokvm-takeover-init --reap' "$TMP/after.txt" || { echo 'PID 1 was not replaced' >&2; exit 1; }
# BusyBox reboot only signals PID 1. The helper reboots the machine.
ssh -p "$SECOND" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o "UserKnownHostsFile=$TMP/rescue_known" -o ConnectTimeout=8 \
  root@127.0.0.1 'kill -TERM 1' >/dev/null 2>&1 || true
dropped=0
for _ in $(seq 1 45); do
  if ! ssh_vm true >/dev/null 2>&1; then
    dropped=1
    break
  fi
  sleep 2
done
[[ $dropped -eq 1 ]] || { echo 'SSH never dropped after takeover reboot' >&2; exit 1; }
for _ in $(seq 1 120); do
  if ssh_vm true >/dev/null 2>&1; then break; fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'QEMU exited during takeover reboot' >&2; exit 1; fi
  sleep 2
done
ssh_vm true >/dev/null 2>&1 || { echo 'Installed system did not return after takeover reboot' >&2; exit 1; }
before_name=$(grep '^PRETTY_NAME=' "$TMP/before.txt")
after_name=$(ssh_vm 'grep ^PRETTY_NAME= /etc/os-release')
[[ $before_name == "$after_name" ]] || { echo 'A different system returned after takeover reboot' >&2; exit 1; }
echo TAKEOVER_REBOOT_OK
echo 'Recovery: reboot returns to the installed system. Live takeover stays experimental until that reboot is proven.'
NOW=$(stat -c '%Y %s' "$SRC")
[[ $NOW == "$SRC_STAT" ]] || { echo 'Source disk was modified' >&2; exit 1; }
echo TAKEOVER_LIVE_RECORDED
