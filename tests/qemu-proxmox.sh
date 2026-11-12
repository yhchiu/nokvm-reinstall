#!/usr/bin/env bash
# Proxmox VE 9 conversion and bridge rollback on a disposable Debian 13 qcow2.
# The source image is copied. QEMU never opens the source or a host disk.
set -Eeuo pipefail
umask 077
SRC=${1:-}
KEY=${2:-}
PORT=${NOKVM_QEMU_PORT:-22228}
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[[ ${NOKVM_RUN_QEMU_E2E:-} == 'YES_ON_EPHEMERAL_DISK' ]] || {
  echo 'Set NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK to opt in' >&2
  exit 2
}
[[ -f $SRC && -f $KEY && -f $ROOT/bin/nokvm-reinstall ]] || {
  echo 'Usage: tests/qemu-proxmox.sh SOURCE.qcow2 /path/to/PRIVATE_KEY' >&2
  exit 2
}
[[ $SRC != /dev/* ]] || { echo 'Refusing a host block device' >&2; exit 2; }
for cmd in qemu-system-x86_64 qemu-img ssh python3; do
  command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }
done
TMP=$(mktemp -d)
PID=
cleanup() {
  local rc=$?
  if [[ -n ${PID:-} ]]; then kill "$PID" 2>/dev/null || :; wait "$PID" 2>/dev/null || :; fi
  if [[ $rc -ne 0 && -d ${TMP:-} ]]; then
    mkdir -p /root/nokvm-proxmox-debug
    cp -a "$TMP/." /root/nokvm-proxmox-debug/ || :
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
SRC_STAT=$(stat -c '%Y %s' "$SRC")
cp -a --sparse=always "$SRC" "$TMP/guest.qcow2"
qemu-system-x86_64 -cpu host -m "${NOKVM_QEMU_MEM:-8192}" -nographic \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
  -device "e1000,netdev=n0,mac=${NOKVM_QEMU_MAC:-52:54:00:12:34:56}" \
  -drive "file=$TMP/guest.qcow2,if=virtio,format=qcow2" >"$TMP/qemu.log" 2>&1 &
PID=$!
ssh_vm() {
  ssh -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$TMP/known" -o ConnectTimeout=8 \
    -o ServerAliveInterval=30 -o ServerAliveCountMax=10 \
    root@127.0.0.1 "$@"
}
ssh_tty() {
  ssh -tt -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$TMP/known" -o ConnectTimeout=8 \
    -o ServerAliveInterval=30 -o ServerAliveCountMax=10 \
    root@127.0.0.1 "$@"
}
ssh_up() {
  ssh -p "$PORT" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$TMP/known" -o ConnectTimeout=3 -o ConnectionAttempts=1 \
    root@127.0.0.1 true >/dev/null 2>&1
}
wait_ssh() {
  local n
  for n in $(seq 1 "$1"); do
    if ssh_up; then return 0; fi
    if ! kill -0 "$PID" 2>/dev/null; then return 1; fi
    sleep 2
  done
  return 1
}
# systemctl reboot can leave sshd accepting logins for several seconds.
# A successful probe during that window is still the old boot.
reboot_vm() {
  local label=$1 dropped=0 n
  ssh_vm 'systemctl reboot' || true
  for n in $(seq 1 45); do
    if ! ssh_up; then
      dropped=1
      break
    fi
    sleep 2
  done
  [[ $dropped -eq 1 ]] || { echo "SSH never dropped after $label" >&2; exit 1; }
  wait_ssh 150 || { echo "SSH did not return after $label" >&2; ssh_vm true || true; exit 1; }
}
wait_one_default() {
  local n
  for n in $(seq 1 30); do
    if ssh_vm 'test "$(ip -4 route show default | wc -l | tr -d "[:space:]")" = 1'; then
      return 0
    fi
    sleep 2
  done
  echo 'Default route did not settle to one' >&2
  ssh_vm 'ip -4 route' || true
  return 1
}
wait_ssh 150 || { echo 'Debian SSH never started' >&2; exit 1; }
echo OS_SSH_OK
tar -C "$ROOT" --exclude .git -czf - . | ssh_vm 'mkdir -p /root/nokvm-reinstall && tar -C /root/nokvm-reinstall -xzf -'
ssh_vm 'chmod 755 /root/nokvm-reinstall/bin/nokvm-reinstall'
ssh_vm bash -s <<'GUEST'
set -euo pipefail
rm -f /etc/resolv.conf
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
chmod 644 /etc/resolv.conf
printf 'APT::Get::Assume-Yes "true";\nDpkg::Options {"--force-confdef";"--force-confold";};\n' > /etc/apt/apt.conf.d/99nokvm-test
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::ForceIPv4=true update
apt-get -o Acquire::ForceIPv4=true install -y curl ca-certificates
/root/nokvm-reinstall/bin/nokvm-reinstall proxmox check
/root/nokvm-reinstall/bin/nokvm-reinstall proxmox prepare-kernel
GUEST
echo PROXMOX_KERNEL_PREPARED
reboot_vm 'the PVE kernel reboot'
wait_one_default || exit 1
kernel=$(ssh_vm 'uname -r')
printf 'kernel %s\n' "$kernel"
[[ $kernel == *-pve ]] || { echo 'Not running a Proxmox kernel' >&2; exit 1; }
echo PROXMOX_KERNEL_OK
ssh_vm bash -s <<'GUEST'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
printf 'postfix postfix/main_mailer_type select No configuration\npostfix postfix/mailname string vm-e2e.example\n' | debconf-set-selections
/root/nokvm-reinstall/bin/nokvm-reinstall proxmox install
GUEST
echo PROXMOX_PACKAGES_INSTALLED
# ifupdown2 reloads networking during install and can leave two default
# routes until the next boot. verify and bridge-apply both refuse that.
reboot_vm 'the package reboot'
wait_one_default || exit 1
kernel=$(ssh_vm 'uname -r')
printf 'kernel %s\n' "$kernel"
[[ $kernel == *-pve ]] || { echo 'Not running a Proxmox kernel after package install' >&2; exit 1; }
ssh_vm '/root/nokvm-reinstall/bin/nokvm-reinstall proxmox verify'
echo PROXMOX_VERIFY_OK
for _ in $(seq 1 60); do
  if ssh_vm 'ss -ltn | grep -q ":8006"'; then echo PROXMOX_8006_OK; break; fi
  sleep 2
done
ssh_vm 'ss -ltn | grep -q ":8006"' || { echo 'pveproxy is not listening on 8006' >&2; exit 1; }
ORIG_HASH=$(ssh_vm 'sha256sum /etc/network/interfaces' | awk '{print $1}')
[[ $ORIG_HASH =~ ^[a-f0-9]{64}$ ]] || { echo 'Could not hash interfaces' >&2; exit 1; }
probe=$(ssh_vm bash -s <<'GUEST'
set -euo pipefail
route=$(ip -4 route show default | head -n1)
iface=$(awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' <<<"$route")
gw=$(awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}' <<<"$route")
addr=$(ip -4 -o addr show dev "$iface" scope global | awk '{print $4; exit}')
printf '%s\n%s\n%s\n' "$iface" "$addr" "$gw"
GUEST
)
IFACE=$(printf '%s\n' "$probe" | sed -n '1p')
ADDR=$(printf '%s\n' "$probe" | sed -n '2p')
GW=$(printf '%s\n' "$probe" | sed -n '3p')
[[ $IFACE =~ ^[a-zA-Z0-9_.:-]{1,15}$ && $ADDR == */* && $GW =~ ^[0-9.]+$ ]] || {
  echo "Bad network probe: $IFACE $ADDR $GW" >&2
  exit 1
}
echo "BRIDGE_INPUT $IFACE $ADDR $GW"
ssh_vm "/root/nokvm-reinstall/bin/nokvm-reinstall proxmox bridge-plan --interface $IFACE --address $ADDR --gateway $GW"
apply_bridge() {
  local timeout=$1
  # ifreload can drop the applying SSH session. Start it in the background so
  # a second session can confirm, or the timer can roll back, without waiting.
  if [[ -s $TMP/apply.pid ]]; then
    kill "$(cat "$TMP/apply.pid")" 2>/dev/null || true
    wait "$(cat "$TMP/apply.pid")" 2>/dev/null || true
  fi
  set +e
  printf 'APPLY BRIDGE vmbr0\n' | ssh_tty \
    "/root/nokvm-reinstall/bin/nokvm-reinstall proxmox bridge-apply --timeout $timeout" \
    >"$TMP/apply-$timeout.log" 2>&1 &
  echo $! > "$TMP/apply.pid"
  set -e
}
wait_pending() {
  local n
  for n in $(seq 1 40); do
    if ssh_vm 'test -s /var/lib/nokvm-reinstall/proxmox/bridge.pending'; then return 0; fi
    sleep 2
  done
  return 1
}
restore_simple() {
  local n
  ssh_vm 'cp -a /var/lib/nokvm-reinstall/proxmox/interfaces.before /etc/network/interfaces && ifreload -a' || true
  for n in $(seq 1 40); do
    if ssh_vm "test \$(sha256sum /etc/network/interfaces | awk '{print \$1}') = $ORIG_HASH && ip -4 route show default | grep -q 'dev $IFACE'"; then
      return 0
    fi
    sleep 2
  done
  echo 'Simple network did not return' >&2
  return 1
}
apply_bridge 180
wait_pending || { echo 'Bridge apply did not become pending' >&2; exit 1; }
for _ in $(seq 1 30); do
  if ssh_vm "ip -4 -o addr show dev vmbr0 scope global | awk '{print \$4}' | grep -Fxq '$ADDR'"; then break; fi
  sleep 2
done
ssh_vm "ip -4 -o addr show dev vmbr0 scope global | awk '{print \$4}' | grep -Fxq '$ADDR'" || {
  echo 'vmbr0 did not take the planned address' >&2
  exit 1
}
printf 'CONFIRM BRIDGE CONNECTIVITY\n' | ssh_tty \
  '/root/nokvm-reinstall/bin/nokvm-reinstall proxmox bridge-confirm' >"$TMP/confirm.log" 2>&1
ssh_vm 'test ! -e /var/lib/nokvm-reinstall/proxmox/bridge.pending && grep -qx confirmed /var/lib/nokvm-reinstall/proxmox/bridge.status'
echo BRIDGE_CONFIRM_OK
restore_simple
ssh_vm "/root/nokvm-reinstall/bin/nokvm-reinstall proxmox bridge-plan --interface $IFACE --address $ADDR --gateway $GW"
apply_bridge 60
rolled=0
for _ in $(seq 1 60); do
  if ssh_vm 'test ! -e /var/lib/nokvm-reinstall/proxmox/bridge.pending && grep -qx rolled-back /var/lib/nokvm-reinstall/proxmox/bridge.status'; then
    rolled=1
    break
  fi
  sleep 2
done
[[ $rolled -eq 1 ]] || { echo 'Timer did not roll the bridge back' >&2; exit 1; }
ssh_vm "test \$(sha256sum /etc/network/interfaces | awk '{print \$1}') = $ORIG_HASH"
ssh_vm "ip -4 route show default | grep -q 'dev $IFACE'"
echo BRIDGE_TIMEOUT_ROLLBACK_OK
ssh_vm "/root/nokvm-reinstall/bin/nokvm-reinstall proxmox bridge-plan --interface $IFACE --address $ADDR --gateway $GW"
apply_bridge 300
wait_pending || { echo 'Reboot test did not become pending' >&2; exit 1; }
ssh_vm 'systemctl is-enabled --quiet nokvm-bridge-rollback-boot.timer'
reboot_vm 'the pending-bridge reboot'
rolled=0
for _ in $(seq 1 70); do
  if ssh_vm 'test ! -e /var/lib/nokvm-reinstall/proxmox/bridge.pending && grep -qx rolled-back /var/lib/nokvm-reinstall/proxmox/bridge.status'; then
    rolled=1
    break
  fi
  sleep 2
done
[[ $rolled -eq 1 ]] || { echo 'Boot timer did not roll the bridge back' >&2; exit 1; }
ssh_vm "test \$(sha256sum /etc/network/interfaces | awk '{print \$1}') = $ORIG_HASH"
ssh_vm "ip -4 route show default | grep -q 'dev $IFACE'"
echo BRIDGE_REBOOT_ROLLBACK_OK
NOW=$(stat -c '%Y %s' "$SRC")
[[ $NOW == "$SRC_STAT" ]] || { echo 'Source disk was modified' >&2; exit 1; }
echo PROXMOX_QEMU_PASS
