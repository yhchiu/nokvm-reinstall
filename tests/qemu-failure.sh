#!/usr/bin/env bash
# Repeatable failure cases. Checksum rejection needs a prepared DHCP rescue.
# The QEMU cases are opt-in and use disposable files only.
set -Eeuo pipefail
umask 077
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
KEY=${1:-}
BOOT=${NOKVM_BOOT_DIR:-/boot/nokvm-rescue}
WORK=${NOKVM_WORK_DIR:-/root/nokvm-rescue}
[[ ${NOKVM_RUN_QEMU_E2E:-} == 'YES_ON_EPHEMERAL_DISK' ]] || {
  echo 'Set NOKVM_RUN_QEMU_E2E=YES_ON_EPHEMERAL_DISK to opt in' >&2; exit 2
}
[[ -f $KEY && -s $BOOT/vmlinuz-lts && -f $WORK/state && -f $WORK/boot.sha256 ]] || {
  echo 'Usage: tests/qemu-failure.sh /path/to/PRIVATE_KEY (after rescue prepare)' >&2; exit 2
}

reject_bad_checksum() {
  local tmp rc
  tmp=$(mktemp -d)
  cp -a "$WORK/state" "$WORK/rescue-hostkey.pub" "$tmp/"
  awk '{ $1="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"; print }' \
    "$WORK/boot.sha256" > "$tmp/boot.sha256"
  set +e
  NOKVM_WORK_DIR=$tmp NOKVM_BOOT_DIR=$BOOT "$ROOT/tests/qemu-rescue-ssh.sh" "$KEY"
  rc=$?
  set -e
  rm -rf "$tmp"
  [[ $rc -ne 0 ]] || { echo 'Bad boot.sha256 was accepted' >&2; exit 1; }
  echo CHECKSUM_REJECTED
}

reject_low_ram() {
  # shellcheck disable=SC1090
  source "$WORK/state"
  local port=22224 tmp pid
  tmp=$(mktemp -d)
  printf '[127.0.0.1]:%s %s\n' "$port" "$(cat "$WORK/rescue-hostkey.pub")" > "$tmp/known_hosts"
  qemu-system-x86_64 -m 256 -nographic -no-reboot -nodefaults \
    -serial mon:stdio -kernel "$BOOT/vmlinuz-lts" -initrd "$BOOT/initramfs-rescue.gz" \
    -append 'console=ttyS0 rdinit=/init' \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" \
    -device "e1000,netdev=n0,mac=$mac" >"$tmp/qemu.log" 2>&1 &
  pid=$!
  local n ok=0
  for n in $(seq 1 20); do
    if ssh -n -p "$port" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
        -o "UserKnownHostsFile=$tmp/known_hosts" -o ConnectTimeout=2 \
        root@127.0.0.1 true >/dev/null 2>&1; then
      ok=1
      break
    fi
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 2
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$tmp"
  [[ $ok == 0 ]] || { echo 'Low-RAM rescue accepted SSH' >&2; exit 1; }
  echo LOW_RAM_NO_SSH
}

reject_wrong_disk() {
  # shellcheck disable=SC1090
  source "$WORK/state"
  local port=22225 tmp pid disk
  tmp=$(mktemp -d)
  qemu-img create -f qcow2 "$tmp/a.qcow2" 1G >/dev/null
  qemu-img create -f qcow2 "$tmp/b.qcow2" 1G >/dev/null
  printf '[127.0.0.1]:%s %s\n' "$port" "$(cat "$WORK/rescue-hostkey.pub")" > "$tmp/known_hosts"
  qemu-system-x86_64 -m 3072 -nographic -no-reboot -nodefaults \
    -kernel "$BOOT/vmlinuz-lts" -initrd "$BOOT/initramfs-rescue.gz" \
    -append 'console=ttyS0 rdinit=/init' \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$port-:22" \
    -device "e1000,netdev=n0,mac=$mac" \
    -drive "file=$tmp/a.qcow2,if=virtio,format=qcow2" \
    -drive "file=$tmp/b.qcow2,if=virtio,format=qcow2" >"$tmp/qemu.log" 2>&1 &
  pid=$!
  local n
  for n in $(seq 1 90); do
    if ssh -n -p "$port" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
        -o "UserKnownHostsFile=$tmp/known_hosts" -o ConnectTimeout=3 \
        root@127.0.0.1 true >/dev/null 2>&1; then
      break
    fi
    if ! kill -0 "$pid" 2>/dev/null; then echo 'Wrong-disk rescue exited' >&2; cat "$tmp/qemu.log" >&2; exit 1; fi
    sleep 2
    [[ $n == 90 ]] && { echo 'Wrong-disk rescue SSH timeout' >&2; exit 1; }
  done
  ssh -n -p "$port" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$tmp/known_hosts" root@127.0.0.1 \
    'set -e; mkfs.ext4 -F /dev/vdb; mkdir -p /mnt/target; mount /dev/vdb /mnt/target; mkdir -p /mnt/target/root; printf debian13 > /mnt/target/root/nokvm-target' \
    || { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; echo 'Could not prepare the wrong-disk fixture' >&2; exit 1; }
  set +e
  ssh -n -p "$port" -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$tmp/known_hosts" root@127.0.0.1 \
    'nokvm-reinstall target finalize --distro debian13 --root /mnt/target --disk /dev/vda' \
    >"$tmp/finalize.out" 2>&1
  local rc=$?
  set -e
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  if [[ $rc -eq 0 ]] || ! grep -q 'does not belong directly' "$tmp/finalize.out"; then
    echo 'Wrong disk was not refused' >&2
    cat "$tmp/finalize.out" >&2
    rm -rf "$tmp"
    exit 1
  fi
  rm -rf "$tmp"
  echo WRONG_DISK_REJECTED
}

oneshot_consumed() {
  local img loop mnt pid log
  command -v grub-install >/dev/null || { echo 'grub-install required' >&2; exit 1; }
  img=$(mktemp)
  truncate -s 128M "$img"
  parted -s "$img" mklabel msdos mkpart primary ext4 1MiB 100%
  loop=$(losetup -fP --show "$img")
  local size
  size=$(blockdev --getsize64 "$loop")
  if [[ $size -gt 200000000 ]]; then echo 'Refusing unexpected loop device' >&2; losetup -d "$loop"; exit 1; fi
  mnt=$(mktemp -d)
  mkfs.ext4 -F "${loop}p1"
  mount "${loop}p1" "$mnt"
  grub-install --target=i386-pc --boot-directory="$mnt/boot" "$loop"
  mkdir -p "$mnt/boot/grub"
  cat > "$mnt/boot/grub/grub.cfg" << 'EOF'
set timeout=1
set default=0
set pager=0
insmod serial
serial --unit=0 --speed=115200
terminal_input serial
terminal_output serial
if [ -s $prefix/grubenv ]; then
  load_env
fi
if [ "${next_entry}" ]; then
  set default="${next_entry}"
  set next_entry=
  save_env next_entry
fi
menuentry normal {
  echo NORMAL_BOOT
  sleep 2
}
menuentry oneshot --id oneshot {
  echo ONESHOT_BOOT
  sleep 2
}
EOF
  grub-editenv "$mnt/boot/grub/grubenv" set next_entry=oneshot
  sync
  umount "$mnt"
  losetup -d "$loop"
  log=$(mktemp)
  qemu-system-x86_64 -m 256 -nographic -no-reboot -boot order=c \
    -drive "file=$img,format=raw,if=ide" >"$log" 2>&1 &
  pid=$!
  local i
  for i in $(seq 1 40); do
    grep -a -q 'ONESHOT_BOOT' "$log" && break
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 1
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  grep -a -q 'ONESHOT_BOOT' "$log" || { echo 'One-shot entry did not boot' >&2; cat "$log" >&2; exit 1; }
  : > "$log"
  qemu-system-x86_64 -m 256 -nographic -no-reboot -boot order=c \
    -drive "file=$img,format=raw,if=ide" >"$log" 2>&1 &
  pid=$!
  for i in $(seq 1 40); do
    grep -a -q 'NORMAL_BOOT' "$log" && break
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 1
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  grep -a -q 'NORMAL_BOOT' "$log" || { echo 'Second boot did not return to the normal entry' >&2; cat "$log" >&2; exit 1; }
  loop=$(losetup -fP --show "$img")
  mount "${loop}p1" "$mnt"
  if grub-editenv "$mnt/boot/grub/grubenv" list | grep -E -q '^next_entry=.+'; then
    echo 'next_entry survived the one-shot boot' >&2
    umount "$mnt"
    losetup -d "$loop"
    exit 1
  fi
  umount "$mnt"
  losetup -d "$loop"
  rm -f "$img" "$log"
  rmdir "$mnt"
  echo ONESHOT_CONSUMED
}

reject_bad_checksum
reject_low_ram
reject_wrong_disk
oneshot_consumed
echo 'QEMU failure injection PASS'
