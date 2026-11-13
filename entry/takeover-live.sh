#!/usr/bin/env bash
# Experimental live systemd PID 1 takeover. NON-PORTABLE AND HIGH RISK.
# This module never operates unless explicitly selected and confirmed.
set -Eeuo pipefail
umask 077
BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../lib/common.sh
source "$BASE/lib/common.sh"
RAM=/run/nokvm-live
SOURCE=/root/nokvm-rescue/rootfs
PORT=2222
LIVE=0
OOB=0
ACTION=${1:-help}; shift || :
while (($#)); do
    case "$1" in
        --experimental-live) LIVE=1; shift;;
        --oob-confirmed) OOB=1; shift;;
        -h|--help) ACTION=help; shift;;
        *) nr_die "Unknown takeover-live option: $1";;
    esac
done
usage() {
    cat <<'HELP'
EXPERIMENTAL LIVE PID 1 takeover — disposable VM or server with OOB ONLY.
  nokvm-reinstall entry takeover live-check
  nokvm-reinstall entry takeover live-prepare --oob-confirmed
  nokvm-reinstall entry takeover live-cleanup  # before reexec only
  # SSH using another computer/session to TCP 2222:
  ssh -p 2222 root@SERVER_IP 'touch /ssh-confirmed'
  nokvm-reinstall entry takeover live-execute \
       --experimental-live --oob-confirmed

live-prepare copies the previously built Alpine rescue rootfs into a private
RAM tmpfs, starts its independent sshd on TCP 2222, and compiles a STATIC PID 1
helper. live-execute uses a bind mount over systemd's existing executable and
calls systemctl daemon-reexec, attempting to pivot PID 1 to the RAM root.
This method is NOT supported for production and may kernel-panic / lose SSH.
It never attempts to partition/format. Following a successful takeover,
old-root mounts and processes must be cleaned up by an expert operator.
NO automatic rollback or generic cross-version compatibility guarantee.
HELP
}
live_check() {
    nr_root
    [[ $(uname -m) == x86_64 ]] || nr_die 'Live takeover supports x86_64 only'
    [[ -d /run && $(findmnt -n -o FSTYPE -T /run) == tmpfs ]] || nr_die '/run must be tmpfs'
    [[ -d $SOURCE && -x $SOURCE/usr/sbin/sshd ]] || nr_die 'Build and prepare Alpine rescue rootfs first'
    [[ -s $SOURCE/root/.ssh/authorized_keys && -s $SOURCE/etc/ssh/ssh_host_ed25519_key ]] || nr_die 'Missing rescue SSH identity'
    [[ $(ps -p 1 -o comm=) == systemd ]] || nr_die 'Only systemd PID 1 considered for experimental takeover'
    local init
    init=$(readlink /proc/1/exe)
    [[ $init == /usr/lib/systemd/systemd || $init == /lib/systemd/systemd ]] || nr_die "Unexpected PID 1 executable: $init"
    [[ $(readlink /proc/1/ns/mnt) == "$(readlink /proc/self/ns/mnt)" ]] || nr_die 'PID 1 uses a different mount namespace'
    nr_require mount; nr_require chroot; nr_require cc; nr_require readelf
    nr_require systemctl; nr_require mountpoint; nr_require findmnt
    nr_warn 'Live PID 1 takeover is NOT a universally supported entry method; external power recovery is mandatory.'
}
live_prepare() {
    ((OOB)) || nr_die 'Must supply --oob-confirmed: independent power/console recovery is required'
    live_check
    [[ ! -e $RAM ]] || nr_die "Existing staging path $RAM; refuse to overwrite"
    local needed available size
    needed=$(du -sk "$SOURCE" | awk '{print $1}')
    available=$(awk '/MemAvailable:/ {print $2}' /proc/meminfo)
    ((available > needed * 3 + 524288)) || nr_die 'Insufficient RAM for stage, original services and installer'
    size=$((needed * 2 / 1024 + 128))
    install -d -m 700 "$RAM"
    if ! mount -t tmpfs -o "size=${size}m,mode=0700,nosuid,nodev" tmpfs "$RAM"; then
        rmdir "$RAM" || :; nr_die 'Could not mount dedicated RAM filesystem'
    fi
    nr_log 'Copying rescue environment into RAM; no existing disk is modified'
    cp -a "$SOURCE/." "$RAM/"
    mkdir -p "$RAM"/{old_root,proc,sys,dev,dev/pts,run,usr/local/sbin}
    # The replacement init must be a statically linked ELF, not a shell
    # script requiring a loader from the original root filesystem.
    cc -O2 -Wall -Wextra -Werror -static "$BASE/entry/takeover-init.c" -o "$RAM/usr/local/sbin/nokvm-takeover-init"
    if readelf -l "$RAM/usr/local/sbin/nokvm-takeover-init" | grep -q INTERP; then
        nr_die 'takeover-init is not static'
    fi
    "$RAM/usr/local/sbin/nokvm-takeover-init" --self-test
    mount -t proc proc "$RAM/proc"
    mount -t sysfs sysfs "$RAM/sys"
    mount -t devtmpfs devtmpfs "$RAM/dev"
    mount -t devpts devpts "$RAM/dev/pts"
    chmod 700 "$RAM/root" "$RAM/root/.ssh"
    chroot "$RAM" /usr/sbin/sshd -t
    chroot "$RAM" /usr/sbin/sshd -D -e -p "$PORT" > "$RAM/run/takeover-sshd.log" 2>&1 &
    echo $! > "$RAM/run/takeover-sshd.pid"
    sleep 1
    kill -0 "$(cat "$RAM/run/takeover-sshd.pid")" || nr_die 'Secondary rescue SSH exited'
    printf 'prepared\n' > "$RAM/takeover.ready"
    nr_warn "SECONDARY SSH on TCP/$PORT. Log in and run: touch /ssh-confirmed"
    nr_warn 'Do NOT run live-execute without OOB power/console recovery and a tested second SSH session.'
}
live_cleanup() {
    nr_root
    [[ $(ps -p 1 -o comm=) == systemd ]] || nr_die 'Cleanup unavailable after a real PID 1 replacement'
    mountpoint -q "$RAM" || nr_die 'No takeover RAM staging mount'
    nr_confirm_isolate
    nr_confirm 'REMOVE UNUSED RAM TAKEOVER STAGE' || nr_die 'Confirmation declined'
    if [[ -s $RAM/run/takeover-sshd.pid ]]; then
        kill "$(cat "$RAM/run/takeover-sshd.pid")" 2>/dev/null || :
    fi
    local path
    for path in dev/pts dev sys proc; do
        mountpoint -q "$RAM/$path" && umount "$RAM/$path" || :
    done
    umount "$RAM" || nr_die 'RAM staging is still in use; disconnect secondary SSH'
    rmdir "$RAM" || :
    nr_log 'Unused takeover RAM staging removed. Original host is unchanged.'
}

live_execute() {
    ((LIVE && OOB)) || nr_die 'Requires --experimental-live AND --oob-confirmed'
    [[ ${NOKVM_ENABLE_LIVE_TAKEOVER:-} == 'I_ACCEPT_UNRECOVERABLE_PID1_FAILURE' ]] || nr_die 'Missing explicit NOKVM_ENABLE_LIVE_TAKEOVER risk acknowledgement'
    live_check
    [[ -s $RAM/takeover.ready && -f $RAM/ssh-confirmed ]] || nr_die 'Secondary SSH login has not confirmed readiness'
    [[ -x $RAM/usr/local/sbin/nokvm-takeover-init ]] || nr_die 'Missing static PID 1 helper'
    local init
    init=$(readlink /proc/1/exe)
    [[ ! -L $init ]] || nr_die 'Unexpected symlink for real init executable'
    nr_confirm_isolate
    nr_confirm 'I ACCEPT POSSIBLE KERNEL PANIC' || nr_die 'Confirmation declined'
    nr_confirm 'REPLACE LIVE PID1 NOW' || nr_die 'Confirmation declined'
    nr_warn 'No guaranteed return to original PID 1. Attempting re-exec now.'
    sync
    mount --bind "$RAM/usr/local/sbin/nokvm-takeover-init" "$init"
    # This is the explicitly unsupported/research-only operation. Depending
    # on systemd build, daemon-reexec may not exec the overridden path.
    systemctl daemon-reexec
    nr_warn 'daemon-reexec returned; check the secondary SSH session and PID 1. Do not format disks yet.'
}
case "$ACTION" in
    live-check) live_check;;
    live-prepare) live_prepare;;
    live-cleanup) live_cleanup;;
    live-execute) live_execute;;
    help|-h|--help) usage;;
    *) usage; exit 2;;
esac
