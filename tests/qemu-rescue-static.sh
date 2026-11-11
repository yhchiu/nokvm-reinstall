#!/usr/bin/env bash
# QEMU boot of a SIDE-BUILD static rescue. Does not use /boot/nokvm-rescue.
# Prepare first, without arming and without editing host GRUB:
#   NOKVM_RESCUE_WORK=/root/nokvm-rescue-static \
#   NOKVM_RESCUE_BOOT=/root/nokvm-rescue-static-boot \
#   ./bin/nokvm-reinstall rescue prepare --ssh-key KEY.pub --network static \
#     --address 10.0.2.15/24 --gateway 10.0.2.2 --dns 1.1.1.1
# QEMU user-net delivers that address. The test refuses any other static plan.
set -Eeuo pipefail
umask 077
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
KEY=${1:-}
BOOT=${NOKVM_BOOT_DIR:-/root/nokvm-rescue-static-boot}
WORK=${NOKVM_WORK_DIR:-/root/nokvm-rescue-static}
PORT=${NOKVM_QEMU_PORT:-22223}
[[ -f $KEY && -s $BOOT/vmlinuz-lts && -s $BOOT/initramfs-rescue.gz ]] || {
  echo 'Usage: tests/qemu-rescue-static.sh /path/to/PRIVATE_KEY (after a side-build static prepare)' >&2
  exit 2
}
[[ $BOOT != /boot/nokvm-rescue ]] || { echo 'Refusing to treat the host boot rescue as the static image' >&2; exit 2; }
for cmd in qemu-system-x86_64 ssh awk sha256sum; do command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }; done
[[ -f $WORK/state ]] || { echo 'Missing staged rescue state' >&2; exit 2; }
# shellcheck disable=SC1090
source "$WORK/state"
[[ ${mode:-} == static && ${mac:-} =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || {
  echo 'Static QEMU test requires rescue --network static and a valid MAC' >&2; exit 2
}
[[ ${expected_ip:-} == 10.0.2.15 ]] || { echo "Static image must be prepared for 10.0.2.15, got ${expected_ip:-empty}" >&2; exit 2; }
(cd "$BOOT" && sha256sum -c "$WORK/boot.sha256")
TMP=$(mktemp -d)
PID=
cleanup() { if [[ -n $PID ]]; then kill "$PID" 2>/dev/null || :; wait "$PID" 2>/dev/null || :; fi; rm -rf "$TMP"; }
trap cleanup EXIT
[[ -s $WORK/rescue-hostkey.pub ]] || { echo 'Missing expected rescue host key' >&2; exit 2; }
printf '[127.0.0.1]:%s %s\n' "$PORT" "$(cat "$WORK/rescue-hostkey.pub")" > "$TMP/known_hosts"
qemu-system-x86_64 -m 3072 -nographic -no-reboot -nodefaults \
  -serial mon:stdio -kernel "$BOOT/vmlinuz-lts" -initrd "$BOOT/initramfs-rescue.gz" \
  -append 'console=ttyS0 rdinit=/init' \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22" \
  -device "e1000,netdev=n0,mac=$mac" >"$TMP/qemu.log" 2>&1 &
PID=$!
for attempt in $(seq 1 90); do
  if ssh -n -o StrictHostKeyChecking=yes -o BatchMode=yes -o "UserKnownHostsFile=$TMP/known_hosts" \
      -o ConnectTimeout=2 -o ConnectionAttempts=1 -p "$PORT" -i "$KEY" \
      root@127.0.0.1 'echo NETWORK_CONF; cat /etc/nokvm-rescue/network.conf; echo ADDR; ip -4 -o addr show scope global; echo ADDR_COUNT; ip -4 -o addr show scope global | wc -l; echo ROUTE; ip -4 route show default; echo ROUTE_COUNT; ip -4 route show default | wc -l; echo MACS; cat /sys/class/net/*/address' \
      > "$TMP/ssh.out" 2>/dev/null; then
    grep -q "NR_ADDRESS='10.0.2.15/24'" "$TMP/ssh.out"
    grep -q "NR_GATEWAY='10.0.2.2'" "$TMP/ssh.out"
    grep -q '10.0.2.15/' "$TMP/ssh.out"
    grep -q 'default via 10.0.2.2 ' "$TMP/ssh.out"
    awk '/^ADDR_COUNT$/{getline; gsub(/ /,""); if($0!="1") exit 1}' "$TMP/ssh.out"
    awk '/^ROUTE_COUNT$/{getline; gsub(/ /,""); if($0!="1") exit 1}' "$TMP/ssh.out"
    grep -qi "$mac" "$TMP/ssh.out"
    echo 'QEMU static rescue SSH PASS'
    cat "$TMP/ssh.out"
    exit 0
  fi
  if ! kill -0 "$PID" 2>/dev/null; then echo 'QEMU exited unexpectedly' >&2; cat "$TMP/qemu.log" >&2; exit 1; fi
  sleep 2
done
echo 'QEMU static rescue SSH FAILED' >&2
cat "$TMP/qemu.log" >&2
exit 1
