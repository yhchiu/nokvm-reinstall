#!/usr/bin/env bash
# Build the rescue initramfs twice from the same inputs.
# A third build uses another host key and must not match.
set -Eeuo pipefail
umask 077
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[[ ${NOKVM_RUN_REPRO:-} == YES ]] || {
  echo 'Set NOKVM_RUN_REPRO=YES to build the rescue image twice' >&2
  exit 2
}
[[ $(id -u) -eq 0 ]] || { echo 'root required' >&2; exit 2; }
for cmd in ssh-keygen openssl sha256sum gzip cpio; do
  command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }
done
BASE=$(mktemp -d /root/nokvm-repro.XXXXXX)
cleanup() { rm -rf "$BASE"; }
trap cleanup EXIT
ssh-keygen -q -t ed25519 -N '' -f "$BASE/operator"
ssh-keygen -q -t ed25519 -N '' -f "$BASE/host-a"
ssh-keygen -q -t ed25519 -N '' -f "$BASE/host-b"
NOKVM_RESCUE_ROOT_HASH=$(printf '%s' 'nokvm-repro-root' | openssl passwd -6 -salt nokvmreprosalt1 -stdin)
export NOKVM_RESCUE_ROOT_HASH
export SOURCE_DATE_EPOCH=1700000000

build_one() {
  local name=$1 hostkey=$2
  export NOKVM_RESCUE_WORK="$BASE/$name/work"
  export NOKVM_RESCUE_BOOT="$BASE/$name/boot"
  export NOKVM_RESCUE_HOSTKEY="$hostkey"
  mkdir -p "$NOKVM_RESCUE_WORK" "$NOKVM_RESCUE_BOOT"
  "$ROOT/rescue/build.sh" prepare --ssh-key "$BASE/operator.pub" --network dhcp
}

show_mismatch() {
  local left=$1 right=$2
  mkdir -p "$BASE/left" "$BASE/right"
  gzip -dc "$left" | (cd "$BASE/left" && cpio -idmu --quiet)
  gzip -dc "$right" | (cd "$BASE/right" && cpio -idmu --quiet)
  diff -rq "$BASE/left" "$BASE/right" | head -n 80 >&2 || true
}

build_one a "$BASE/host-a"
build_one b "$BASE/host-a"
ha=$(sha256sum "$BASE/a/boot/initramfs-rescue.gz" | awk '{print $1}')
hb=$(sha256sum "$BASE/b/boot/initramfs-rescue.gz" | awk '{print $1}')
if [[ $ha != "$hb" ]]; then
  echo "reproducible mismatch $ha $hb" >&2
  show_mismatch "$BASE/a/boot/initramfs-rescue.gz" "$BASE/b/boot/initramfs-rescue.gz"
  exit 1
fi
rm -rf "$BASE/a/work/rootfs" "$BASE/b/work/rootfs"
build_one c "$BASE/host-b"
hc=$(sha256sum "$BASE/c/boot/initramfs-rescue.gz" | awk '{print $1}')
[[ $ha != "$hc" ]] || { echo 'different host key did not change the initramfs hash' >&2; exit 1; }
echo REPRO_RESCUE_OK
echo REPRO_HOSTKEY_DIFFERS
