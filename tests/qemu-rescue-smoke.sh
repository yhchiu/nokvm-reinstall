#!/usr/bin/env bash
# Optional: verifies the generated RAM rescue reaches sshd startup without a disk.
set -Eeuo pipefail
BOOT=${1:-/boot/nokvm-rescue}
[[ -s "$BOOT/vmlinuz-lts" && -s "$BOOT/initramfs-rescue.gz" ]] || {
    echo 'Prepare the Alpine rescue artifact first' >&2; exit 2;
}
command -v qemu-system-x86_64 >/dev/null || { echo 'qemu-system-x86_64 missing' >&2; exit 2; }
# No block devices attached. Network QEMU may not match staged physical NIC MAC;
# this is only an initramfs/kernel unpack smoke test, NOT a real SSH/network test.
log=$(mktemp)
trap 'rm -f "$log"' EXIT
timeout 60 qemu-system-x86_64 -m 2048 -nographic -no-reboot \
    -kernel "$BOOT/vmlinuz-lts" -initrd "$BOOT/initramfs-rescue.gz" \
    -append 'console=ttyS0 rdinit=/init' -net none >"$log" 2>&1 || :
if grep -Fq 'RAM rescue booted' "$log"; then
    echo 'QEMU smoke: initramfs boot reached PID 1 (network was deliberately disabled)'
else
    cat "$log" >&2
    echo 'QEMU smoke failed to reach PID 1' >&2
    exit 1
fi
