#!/usr/bin/env bash
# kexec the prepared rescue kernel from inside a QEMU rescue VM.
# There is no GRUB one-shot rollback. The host disk is not attached.
set -Eeuo pipefail
umask 077
KEY=${1:-}
DISK=${2:-}
BOOT=${NOKVM_BOOT_DIR:-/boot/nokvm-rescue}
WORK=${NOKVM_WORK_DIR:-/root/nokvm-rescue}
PORT=${NOKVM_QEMU_PORT:-22229}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[[ ${NOKVM_RUN_QEMU_E2E:-} == 'YES_ON_EPHEMERAL_DISK' ]] || {
  echo 'Set NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK to opt in' >&2
  exit 2
}
[[ -f $KEY && -s $BOOT/vmlinuz-lts && -s $BOOT/initramfs-rescue.gz && -f $WORK/state && -f $WORK/boot.sha256 ]] || {
  echo 'Usage: tests/qemu-kexec.sh /path/to/PRIVATE_KEY [DISK.qcow2]' >&2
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
echo 'kexec has no GRUB one-shot rollback. A reboot returns to the existing bootloader.'
echo KEXEC_QEMU_PASS

# The kernel-only boot above has no disk bootloader. When a disposable image
# is given, kexec from that installed system and then reset the VM. The
# installed system and its GRUB files must come back unchanged.
if [[ -z $DISK ]]; then
  exit 0
fi
[[ -f $DISK && $DISK != /dev/* ]] || { echo 'Refusing a missing image or a host block device' >&2; exit 2; }
for cmd in qemu-img python3; do
  command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }
done
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
PID=
cp -a --sparse=always "$DISK" "$TMP/disk.qcow2"
DISK_PORT=${NOKVM_QEMU_DISK_PORT:-22239}
qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-4096}" -nographic \
  -qmp "unix:$TMP/qmp.sock,server,nowait" \
  -netdev "user,id=n1,hostfwd=tcp:127.0.0.1:$DISK_PORT-:22" \
  -device "e1000,netdev=n1,mac=$mac" \
  -drive "file=$TMP/disk.qcow2,if=virtio,format=qcow2" >"$TMP/disk-qemu.log" 2>&1 &
PID=$!
disk_ssh() {
  ssh -p "$DISK_PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$TMP/disk_known" -o ConnectTimeout=5 root@127.0.0.1 "$@"
}
for _ in $(seq 1 120); do
  if disk_ssh true >/dev/null 2>&1; then break; fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'Disk SSH never started' >&2; exit 1; fi
  sleep 2
done
disk_ssh true >/dev/null 2>&1 || { echo 'Disk SSH never started' >&2; exit 1; }
grub_before=$(disk_ssh 'sha256sum /boot/grub/grub.cfg /etc/grub.d/40_custom')
os_before=$(disk_ssh 'grep ^PRETTY_NAME= /etc/os-release')
disk_ssh 'export DEBIAN_FRONTEND=noninteractive; apt-get -o Acquire::ForceIPv4=true update; apt-get -o Acquire::ForceIPv4=true install -y kexec-tools'
disk_ssh 'mkdir -p /boot/nokvm-rescue /root/nokvm-rescue /root/nokvm-reinstall'
scp -P "$DISK_PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o "UserKnownHostsFile=$TMP/disk_known" \
  "$BOOT/vmlinuz-lts" "$BOOT/initramfs-rescue.gz" \
  root@127.0.0.1:/boot/nokvm-rescue/
scp -P "$DISK_PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
  -o "UserKnownHostsFile=$TMP/disk_known" \
  "$WORK/state" "$WORK/boot.sha256" \
  root@127.0.0.1:/root/nokvm-rescue/
tar -C "$ROOT" --exclude .git -czf - . | disk_ssh 'tar -C /root/nokvm-reinstall -xzf -'
disk_ssh 'chmod 755 /root/nokvm-reinstall/bin/nokvm-reinstall'
disk_ssh '/root/nokvm-reinstall/bin/nokvm-reinstall entry kexec load'
printf 'I ACCEPT KEXEC NETWORK LOSS\nEXECUTE KEXEC NOW\n' | \
  ssh -tt -p "$DISK_PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$TMP/disk_known" -o ConnectTimeout=5 \
    root@127.0.0.1 '/root/nokvm-reinstall/bin/nokvm-reinstall entry kexec execute --experimental-execute' \
    >"$TMP/disk-execute.log" 2>&1 || true
printf '[127.0.0.1]:%s %s\n' "$DISK_PORT" "$(cat "$WORK/rescue-hostkey.pub")" > "$TMP/rescue_disk_known"
rescue_up=0
for _ in $(seq 1 90); do
  if ssh -p "$DISK_PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
      -o "UserKnownHostsFile=$TMP/rescue_disk_known" -o ConnectTimeout=5 \
      root@127.0.0.1 true >/dev/null 2>&1; then
    rescue_up=1
    break
  fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'QEMU exited during disk kexec' >&2; exit 1; fi
  sleep 2
done
[[ $rescue_up -eq 1 ]] || { echo 'Rescue SSH did not return after disk kexec' >&2; exit 1; }
python3 - "$TMP/qmp.sock" <<'PY'
import socket
import sys
import time
path = sys.argv[1]
sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.settimeout(2)
sock.connect(path)

def read_return():
    buf = b""
    deadline = time.time() + 8
    while time.time() < deadline:
        if b'"return"' in buf:
            return buf
        try:
            chunk = sock.recv(65536)
        except socket.timeout:
            continue
        if not chunk:
            break
        buf += chunk
    return buf

sock.recv(65536)
sock.sendall(b'{"execute":"qmp_capabilities"}\n')
if b'"return"' not in read_return():
    sys.exit(1)
sock.sendall(b'{"execute":"system_reset"}\n')
reply = read_return()
if b'"return"' not in reply:
    sys.stderr.write(reply.decode("utf-8", "replace"))
    sys.exit(1)
PY
dropped=0
for _ in $(seq 1 45); do
  if ! ssh -p "$DISK_PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
      -o "UserKnownHostsFile=$TMP/rescue_disk_known" -o ConnectTimeout=3 \
      root@127.0.0.1 true >/dev/null 2>&1; then
    dropped=1
    break
  fi
  sleep 2
done
[[ $dropped -eq 1 ]] || { echo 'SSH never dropped after system_reset' >&2; exit 1; }
for _ in $(seq 1 120); do
  if disk_ssh true >/dev/null 2>&1; then break; fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'QEMU exited after system_reset' >&2; exit 1; fi
  sleep 2
done
disk_ssh true >/dev/null 2>&1 || { echo 'Disk SSH did not return after system_reset' >&2; exit 1; }
grub_after=$(disk_ssh 'sha256sum /boot/grub/grub.cfg /etc/grub.d/40_custom')
os_after=$(disk_ssh 'grep ^PRETTY_NAME= /etc/os-release')
[[ $grub_before == "$grub_after" ]] || { echo 'GRUB files changed across kexec reset' >&2; exit 1; }
[[ $os_before == "$os_after" ]] || { echo 'Installed system did not return after kexec reset' >&2; exit 1; }
echo KEXEC_RESET_OK
