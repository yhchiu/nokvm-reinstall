#!/usr/bin/env bash
# kexec the prepared rescue kernel from inside a QEMU rescue VM.
# There is no GRUB one-shot rollback. The host disk is not attached.
set -Eeuo pipefail
umask 077
KEY=${1:-}
BOOT=${NOKVM_BOOT_DIR:-/boot/nokvm-rescue}
WORK=${NOKVM_WORK_DIR:-/root/nokvm-rescue}
PORT=${NOKVM_QEMU_PORT:-22229}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[[ ${NOKVM_RUN_QEMU_E2E:-} == 'YES_ON_EPHEMERAL_DISK' ]] || {
  echo 'Set NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK to opt in' >&2
  exit 2
}
[[ -f $KEY && -s $BOOT/vmlinuz-lts && -s $BOOT/initramfs-rescue.gz && -f $WORK/state && -f $WORK/boot.sha256 ]] || {
  echo 'Usage: tests/qemu-kexec.sh /path/to/PRIVATE_KEY (after rescue prepare)' >&2
  exit 2
}
for cmd in qemu-system-x86_64 ssh scp; do
  command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }
done
# shellcheck disable=SC1090
source "$WORK/state"
[[ ${mode:-} == dhcp && ${mac:-} =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || {
  echo 'Staged rescue must be DHCP and have a valid MAC' >&2
  exit 2
}
TMP=$(mktemp -d)
PID=
cleanup() {
  local rc=$?
  if [[ -n ${PID:-} ]]; then kill "$PID" 2>/dev/null || :; wait "$PID" 2>/dev/null || :; fi
  if [[ $rc -ne 0 && -d ${TMP:-} ]]; then
    mkdir -p /root/nokvm-kexec-debug
    cp -a "$TMP/." /root/nokvm-kexec-debug/ || :
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
printf '[127.0.0.1]:%s %s\n' "$PORT" "$(cat "$WORK/rescue-hostkey.pub")" > "$TMP/known"
qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-4096}" -nographic -no-reboot \
  -kernel "$BOOT/vmlinuz-lts" -initrd "$BOOT/initramfs-rescue.gz" \
  -append 'console=ttyS0 rdinit=/init kexec_load_disabled=0' \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
  -device "e1000,netdev=n0,mac=$mac" >"$TMP/qemu.log" 2>&1 &
PID=$!
ssh_vm() {
  ssh -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$TMP/known" -o ConnectTimeout=5 root@127.0.0.1 "$@"
}
ssh_tty() {
  ssh -tt -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$TMP/known" -o ConnectTimeout=5 root@127.0.0.1 "$@"
}
for _ in $(seq 1 120); do
  if ssh_vm true >/dev/null 2>&1; then break; fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'Rescue SSH never started' >&2; exit 1; fi
  sleep 2
done
ssh_vm true >/dev/null 2>&1 || { echo 'Rescue SSH never started' >&2; exit 1; }
echo RESCUE_SSH_OK
ssh_vm "printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf"
# apk-tools 3 exits non-zero on Linux 6.1 when fchmodat2 is missing, after
# the package is already installed. Require the kexec binary, not that exit.
ssh_vm bash -s <<'GUEST'
set -uo pipefail
apk add --no-cache kexec-tools > /tmp/apk-kexec.log 2>&1 || true
cat /tmp/apk-kexec.log
command -v kexec >/dev/null
GUEST
echo KEXEC_TOOLS_OK
ssh_vm 'mkdir -p /boot/nokvm-rescue /root/nokvm-rescue /root/nokvm-reinstall'
scp -P "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o "UserKnownHostsFile=$TMP/known" \
  "$BOOT/vmlinuz-lts" "$BOOT/initramfs-rescue.gz" \
  root@127.0.0.1:/boot/nokvm-rescue/
scp -P "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o "UserKnownHostsFile=$TMP/known" \
  "$WORK/state" "$WORK/boot.sha256" \
  root@127.0.0.1:/root/nokvm-rescue/
tar -C "$ROOT" --exclude .git -czf - . | ssh_vm 'tar -C /root/nokvm-reinstall -xzf -'
ssh_vm 'chmod 755 /root/nokvm-reinstall/bin/nokvm-reinstall'
before=$(ssh_vm 'cat /proc/sys/kernel/random/boot_id')
ssh_vm '/root/nokvm-reinstall/bin/nokvm-reinstall entry kexec check' >"$TMP/check.txt" 2>&1
grep -q 'not an automatic one-shot GRUB rollback' "$TMP/check.txt"
cat "$TMP/check.txt"
ssh_vm '/root/nokvm-reinstall/bin/nokvm-reinstall entry kexec load'
ssh_vm '/root/nokvm-reinstall/bin/nokvm-reinstall entry kexec unload'
ssh_vm '/root/nokvm-reinstall/bin/nokvm-reinstall entry kexec load'
echo KEXEC_LOADED
set +e
printf 'I ACCEPT KEXEC NETWORK LOSS\nEXECUTE KEXEC NOW\n' | ssh_tty \
  '/root/nokvm-reinstall/bin/nokvm-reinstall entry kexec execute --experimental-execute' \
  >"$TMP/execute.log" 2>&1
set -e
for _ in $(seq 1 90); do
  if ssh_vm true >/dev/null 2>&1; then break; fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'QEMU exited during kexec' >&2; exit 1; fi
  sleep 2
done
ssh_vm true >/dev/null 2>&1 || { echo 'SSH did not return after kexec' >&2; exit 1; }
after=$(ssh_vm 'cat /proc/sys/kernel/random/boot_id')
[[ $before != "$after" ]] || { echo 'boot_id did not change; kexec did not switch kernels' >&2; exit 1; }
echo KEXEC_BOOT_ID_CHANGED
echo 'kexec has no GRUB one-shot rollback'
echo KEXEC_QEMU_PASS
