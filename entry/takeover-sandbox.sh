#!/usr/bin/env bash
# CALLED ONLY AFTER unshare --mount --pid --fork; switch to throwaway RAM root.
# shellcheck shell=bash
set -Eeuo pipefail
IFS=$'\n\t'
rootfs=${1:?}
[[ $$ -eq 1 ]] || { echo 'Refusing: this is not PID 1 in isolated namespace' >&2; exit 1; }
# Guard: require namespace identity inherited from the parent launch context.
[[ -n ${NOKVM_HOST_MNT_NS:-} && $(readlink /proc/self/ns/mnt) != "$NOKVM_HOST_MNT_NS" ]] || {
    echo 'Refusing without a private mount namespace' >&2; exit 1;
}
work=$(mktemp -d /tmp/nokvm-takeover-poc.XXXXXXXX)
mount -t tmpfs -o mode=0755,size=96m,nosuid,nodev tmpfs "$work"
mkdir -p "$work"/{bin,lib,old_root,proc}
# BusyBox shell + dynamic musl interpreter; no network, no SSH, no host disk writes.
cp -L "$rootfs/bin/busybox" "$work/bin/busybox"
cp -L "$rootfs/lib/ld-musl-x86_64.so.1" "$work/lib/ld-musl-x86_64.so.1"
ln -s busybox "$work/bin/sh"
cd "$work"
# pivot_root needs the new root to be a mountpoint; tmpfs is one.
pivot_root . old_root
# Host root is still mounted under /old_root in this private namespace.
# Detach without killing or changing any host process.
/bin/busybox umount -l /old_root
/bin/busybox sh -c 'echo "PoC OK: pivoted PID 1 to RAM root in private namespace"; test -x /bin/sh'
# PID 1 terminates, destroying private mounts and tmpfs automatically.
