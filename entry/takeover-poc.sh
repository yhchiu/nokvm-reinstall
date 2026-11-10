#!/usr/bin/env bash
# Phase 7: isolated proof-of-concept for pivot_root to Alpine rootfs.
# Deliberately never attempts to replace HOST PID 1 or call telinit u.
set -Eeuo pipefail
umask 077
BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../lib/common.sh
source "$BASE/lib/common.sh"
cmd=${1:-help}; shift || :
ROOTFS=/root/nokvm-rescue/rootfs
while (($#)); do
    case "$1" in
      --rootfs) ROOTFS=${2:?}; shift 2;;
      *) nr_die "Unknown option: $1";;
    esac
 done
usage() {
    cat <<'HELP'
Entry: takeover (ISOLATED EXPERIMENTAL PoC ONLY)
  nokvm-reinstall entry takeover check [--rootfs /root/nokvm-rescue/rootfs]
  nokvm-reinstall entry takeover simulate [--rootfs /root/nokvm-rescue/rootfs]

Tests the pivot_root concept in a throwaway private mount and PID namespace.
It NEVER replaces real PID 1 and DOES NOT enter RAM rescue on the live host.
No 'execute/live' command is provided: marcan/takeover.sh's PID 1 reexec
technique remains unverified for contemporary systemd, kernels and storage.
HELP
}
check() {
    nr_require unshare; nr_require mount; nr_require pivot_root; nr_require mktemp
    [[ -x $ROOTFS/bin/busybox && -e $ROOTFS/lib/ld-musl-x86_64.so.1 ]] || nr_die 'Build Alpine rescue first; missing busybox/musl'
    nr_log 'Mount/PID namespace isolation required. Live host takeover intentionally unsupported.'
}
case "$cmd" in
    check) check;;
    simulate)
        nr_root
        check
        # Isolate both mounts and PID namespace; nested script runs as PID 1.
        exec env NOKVM_HOST_MNT_NS="$(readlink /proc/self/ns/mnt)" \
          unshare --mount --pid --fork --propagation private --mount-proc \
          /bin/bash "$BASE/entry/takeover-sandbox.sh" "$ROOTFS";;
    help|-h|--help) usage;;
    *) usage; exit 2;;
esac
