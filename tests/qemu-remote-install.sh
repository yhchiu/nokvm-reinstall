#!/usr/bin/env bash
# Run the original debian13-remote-install.sh inside a disposable Debian VM.
# The script itself is not modified. The VM disk is a copy. The host disk and
# the source qcow2 are never opened by QEMU.
# Opt-in. Never attach a host disk.
set -Eeuo pipefail
umask 077
SRC=${1:-}
KEY=${2:-}
PORT=${NOKVM_QEMU_PORT:-22224}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[[ ${NOKVM_RUN_QEMU_E2E:-} == 'YES_ON_EPHEMERAL_DISK' ]] || {
  echo 'Set NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK to opt in' >&2
  exit 2
}
[[ -f $SRC && -f $KEY && -f $ROOT/debian13-remote-install.sh ]] || {
  echo 'Usage: tests/qemu-remote-install.sh SOURCE.qcow2 /path/to/PRIVATE_KEY' >&2
  exit 2
}
[[ $SRC != /dev/* ]] || { echo 'Refusing a host block device' >&2; exit 2; }
for cmd in qemu-system-x86_64 qemu-img ssh python3 timeout; do
  command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }
done

TMP=$(mktemp -d)
PID=
cleanup() {
  local rc=$?
  if [[ -n ${PID:-} ]]; then kill "$PID" 2>/dev/null || :; wait "$PID" 2>/dev/null || :; fi
  if [[ $rc -ne 0 && -d ${TMP:-} ]]; then
    mkdir -p /root/nokvm-oneshot-debug
    cp -a "$TMP/." /root/nokvm-oneshot-debug/ || :
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
SRC_STAT=$(stat -c '%Y %s' "$SRC")
cp -a --sparse=always "$SRC" "$TMP/guest.qcow2"
qemu-img info "$TMP/guest.qcow2" >/dev/null
printf 'disk copy ready\n'
qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-4096}" -nographic \
  -qmp "unix:$TMP/qmp.sock,server,nowait" \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
  -device "e1000,netdev=n0,mac=${NOKVM_QEMU_MAC:-52:54:00:12:34:56}" \
  -drive "file=$TMP/guest.qcow2,if=virtio,format=qcow2" >"$TMP/qemu.log" 2>&1 &
PID=$!
ssh_vm() {
  ssh -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$TMP/os_known" -o ConnectTimeout=5 root@127.0.0.1 "$@"
}
for _ in $(seq 1 120); do
  if ssh_vm true >/dev/null 2>&1; then break; fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'Installed Debian SSH never started' >&2; exit 1; fi
  sleep 2
done
ssh_vm true >/dev/null 2>&1 || { echo 'Installed Debian SSH never started' >&2; exit 1; }
echo OS_SSH_OK
tar -C "$ROOT" -czf - debian13-remote-install.sh lib/common.sh lib/boot.sh | ssh_vm 'tar -C /root -xzf -'
ssh_vm 'chmod 755 /root/debian13-remote-install.sh'
ssh_vm bash -s <<'GUEST'
set -euo pipefail
rm -f /etc/resolv.conf
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
chmod 644 /etc/resolv.conf
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::ForceIPv4=true -o Acquire::Retries=5 update
apt-get -o Acquire::ForceIPv4=true -o Acquire::Retries=5 install -y curl ca-certificates cpio gzip openssl
/root/debian13-remote-install.sh check --network dhcp
/root/debian13-remote-install.sh prepare --network dhcp
/root/debian13-remote-install.sh status
/root/debian13-remote-install.sh arm
/root/debian13-remote-install.sh status
GUEST
PASS=$(ssh_vm 'cat /root/debian13-remote-install/installer-password.txt')
[[ $PASS =~ ^[A-Za-z0-9_-]+$ ]] || { echo 'Unexpected installer password' >&2; exit 1; }
# Quote the password. An unquoted leading "-" is a printf option, so askpass
# would send the wrong secret and the installer would reject it.
cat > "$TMP/askpass" <<EOF
#!/bin/sh
printf '%s\n' '$PASS'
EOF
chmod 700 "$TMP/askpass"
got=$("$TMP/askpass")
[[ $got == "$PASS" ]] || { echo 'askpass does not reproduce the installer password' >&2; exit 1; }
echo ONE_SHOT_ARMED
ssh_vm 'systemctl reboot' || true
for _ in $(seq 1 60); do
  if ! ssh_vm true >/dev/null 2>&1; then break; fi
  sleep 2
done
auth=0
for _ in $(seq 1 150); do
  set +e
  timeout 20 env SSH_ASKPASS_REQUIRE=force SSH_ASKPASS="$TMP/askpass" DISPLAY=none \
    ssh -v -p "$PORT" \
      -o PreferredAuthentications=password \
      -o PubkeyAuthentication=no \
      -o NumberOfPasswordPrompts=1 \
      -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=5 \
      installer@127.0.0.1 true >"$TMP/installer-ssh.log" 2>&1
  set -e
  if grep -q 'Authenticated to' "$TMP/installer-ssh.log"; then
    auth=1
    break
  fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'QEMU exited before installer SSH' >&2; exit 1; fi
  sleep 2
done
[[ $auth -eq 1 ]] || { echo 'Installer SSH did not authenticate' >&2; cat "$TMP/installer-ssh.log" >&2; exit 1; }
echo INSTALLER_SSH_OK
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
echo GUEST_RESET
for _ in $(seq 1 120); do
  if ssh_vm true >/dev/null 2>&1; then break; fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'QEMU exited before the original OS returned' >&2; exit 1; fi
  sleep 2
done
ssh_vm true >/dev/null 2>&1 || { echo 'Original OS SSH did not return' >&2; exit 1; }
ssh_vm bash -s <<'GUEST'
set -euo pipefail
. /etc/os-release
printf '%s\n' "$PRETTY_NAME"
next=$(grub-editenv list | awk -F= '$1=="next_entry"{print substr($0, index($0,"=")+1)}')
if [[ -n $next ]]; then
  grub-editenv list
  echo NEXT_ENTRY_STILL_SET
  exit 1
fi
echo NEXT_ENTRY_CLEAR
grep -F 'Debian 13 Remote Installer' /boot/grub/grub.cfg >/dev/null
echo INSTALLER_ENTRY_PRESENT
GUEST
NOW=$(stat -c '%Y %s' "$SRC")
[[ $NOW == "$SRC_STAT" ]] || { echo 'Source disk was modified' >&2; exit 1; }
echo ONESHOT_INSTALLER_PASS
