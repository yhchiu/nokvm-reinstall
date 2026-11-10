#!/usr/bin/env bash
# Real (opt-in) QEMU boot and key-only SSH test. No host disk attached.
set -Eeuo pipefail
umask 077
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BOOT=${NOKVM_BOOT_DIR:-/boot/nokvm-rescue}
WORK=${NOKVM_WORK_DIR:-/root/nokvm-rescue}
KEY=${1:-}
PORT=${NOKVM_QEMU_PORT:-22222}
[[ -f $KEY && -s $BOOT/vmlinuz-lts && -s $BOOT/initramfs-rescue.gz ]] || {
  echo 'Usage: tests/qemu-rescue-ssh.sh /path/to/PRIVATE_KEY (after rescue prepare --network dhcp)' >&2; exit 2;
}
for cmd in qemu-system-x86_64 ssh awk sha256sum; do command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }; done
# The prepared rescue networking must use DHCP for QEMU slirp networking.
[[ -f $WORK/state ]] || { echo 'Missing staged rescue state' >&2; exit 2; }
# Source only root-owned script-generated state from trusted local path.
# shellcheck disable=SC1090
source "$WORK/state"
[[ ${mode:-} == dhcp && ${mac:-} =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || {
  echo 'QEMU SSH test requires rescue --network dhcp and a valid MAC' >&2; exit 2;
}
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
    if ssh -o StrictHostKeyChecking=yes -o BatchMode=yes -o "UserKnownHostsFile=$TMP/known_hosts" \
        -o ConnectTimeout=2 -o ConnectionAttempts=1 -p "$PORT" -i "$KEY" \
        root@127.0.0.1 'nokvm-rescue >/dev/null && ip -4 route show default' > "$TMP/ssh.out" 2>/dev/null; then
        printf 'QEMU live rescue SSH PASS; default route: '; cat "$TMP/ssh.out"
        exit 0
    fi
    if ! kill -0 "$PID" 2>/dev/null; then echo 'QEMU exited unexpectedly' >&2; cat "$TMP/qemu.log" >&2; exit 1; fi
    sleep 2
done
echo 'QEMU rescue SSH FAILED' >&2
cat "$TMP/qemu.log" >&2
exit 1
