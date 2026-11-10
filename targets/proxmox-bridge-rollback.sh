#!/usr/bin/env bash
# Permanent systemd on-boot/on-active rollback guard for remote bridge changes.
# Installed at /usr/local/sbin/nokvm-bridge-rollback by proxmox.sh.
set -Eeuo pipefail
umask 077
STATE=/var/lib/nokvm-reinstall/proxmox
PENDING=$STATE/bridge.pending
CONF=/etc/network/interfaces
LOCK=/run/nokvm-bridge.lock
[[ ${EUID:-1} == 0 ]] || exit 1
exec 9>"$LOCK"
flock -x 9
[[ -f $PENDING && ! -L $PENDING ]] || exit 0
# shellcheck source=../lib/bridge.sh
source /usr/local/lib/nokvm/bridge.sh
nr_bridge_restore_files "$STATE" "$CONF" || exit 1
printf 'rolled-back\n' > "$STATE/bridge.status"
rm -f "$PENDING"
# Connection might not yet exist; systemd can retry networking during boot.
mkdir -p /run/network
if command -v ifreload >/dev/null 2>&1; then ifreload -a || :; fi
logger -t nokvm-reinstall 'Proxmox bridge configuration rolled back' || :
