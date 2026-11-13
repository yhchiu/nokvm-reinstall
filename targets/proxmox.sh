#!/usr/bin/env bash
# Opt-in Proxmox VE 9 conversion of an already booted Debian 13 system.
# No network reload, disk repartition, GRUB override, or reboot is automated.
set -Eeuo pipefail
umask 077
BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../lib/common.sh
source "$BASE/lib/common.sh"
STATE=/var/lib/nokvm-reinstall/proxmox
KEY_URL=https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg
KEY_SHA256=136673be77aba35dcce385b28737689ad64fd785a797e57897589aed08db6e45
KEY_PATH=/usr/share/keyrings/proxmox-archive-keyring.gpg
REPO=/etc/apt/sources.list.d/nokvm-proxmox.sources

usage() {
    cat <<'HELP'
nokvm-reinstall proxmox check
nokvm-reinstall proxmox prepare-kernel
nokvm-reinstall proxmox install
nokvm-reinstall proxmox verify
nokvm-reinstall proxmox bridge-plan --interface eno1 --address 192.0.2.10/24 --gateway 192.0.2.1

prepare-kernel installs the Proxmox signing key, APT source and kernel. It
never reboots. After a manual reboot into a PVE kernel, run `install`.
Bridge switching is guarded by a persistent systemd timer. bridge-apply
may drop SSH; unless a NEW SSH connection confirms connectivity before the
rollback deadline, the previous configuration is restored automatically.
Never rely on this to recover from disk failure or a broken systemd boot.

nokvm-reinstall proxmox bridge-apply [--timeout 180]
nokvm-reinstall proxmox bridge-status
nokvm-reinstall proxmox bridge-confirm
nokvm-reinstall proxmox bridge-rollback
HELP
}

check() {
    nr_root
    [[ -r /etc/os-release ]] || nr_die 'Missing /etc/os-release'
    # shellcheck source=/etc/os-release
    source /etc/os-release
    [[ "${ID:-}" == debian && "${VERSION_CODENAME:-}" == trixie ]] || nr_die 'Proxmox 9 requires booted Debian 13 trixie'
    nr_require apt-get; nr_require curl; nr_require openssl; nr_require sha256sum; nr_require systemctl
    [[ -d /sys/firmware/efi ]] && nr_log 'UEFI detected' || nr_log 'BIOS detected'
    local count
    count=$(ip -4 route show default | wc -l)
    (( count == 1 )) || nr_die 'Ambiguous IPv4 default route; refuse to modify kernel packages'
    nr_log 'Check hostname resolution: ensure $(hostname -f) resolves to a real management IP'
    printf 'Hostname: %s\nIP: %s\n' "$(hostname -f)" "$(hostname -I)"
}

prepare_kernel() {
    check
    mkdir -p "$STATE"
    local tmp; tmp=$(mktemp)
    trap 'rm -f "$tmp"' EXIT
    curl --proto '=https' --tlsv1.2 -fsSL "$KEY_URL" -o "$tmp"
    nr_sha256 "$tmp" "$KEY_SHA256"
    install -m 644 "$tmp" "$KEY_PATH"
    cat > "$REPO" <<'REPOCFG'
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
REPOCFG
    apt-get update
    apt-get install proxmox-default-kernel
    printf 'kernel-prepared\n' > "$STATE/progress"
    trap - EXIT; rm -f "$tmp"
    nr_log 'Kernel prepared. Verify GRUB, reboot manually, then verify uname -r ends in -pve.'
}

install_pve() {
    check
    [[ -r $STATE/progress ]] || nr_die 'Run prepare-kernel first'
    [[ $(uname -r) == *-pve ]] || nr_die 'Not booted into Proxmox kernel. Reboot/verify before installing PVE.'
    # Intentionally interactive. This may prompt for Postfix configuration.
    apt-get install proxmox-ve postfix open-iscsi chrony ifupdown2
    printf 'packages-installed\n' > "$STATE/progress"
    nr_log 'Installed Proxmox packages; network bridge is NOT applied automatically.'
}

verify() {
    check
    local pkg
    for pkg in proxmox-default-kernel proxmox-ve pve-manager ifupdown2 openssh-server; do
        if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -Fq 'install ok installed'; then
            printf '%-28s present\n' "$pkg"
        else
            printf '%-28s MISSING\n' "$pkg"
        fi
    done
    printf 'Running kernel: %s\n' "$(uname -r)"
    systemctl is-enabled networking.service || :
    systemctl is-enabled ssh.service || :
    systemctl is-enabled pveproxy.service || :
    ip -br addr
    ip route
    nr_log 'If networking.service is disabled or SSH access unverified, do NOT reboot.'
}

bridge_plan() {
    check
    local iface='' addr='' gw='' opt
    while (($#)); do
        opt=$1
        case $opt in
          --interface) iface=${2:?}; shift 2;;
          --address) addr=${2:?}; shift 2;;
          --gateway) gw=${2:?}; shift 2;;
          *) nr_die "Unknown option: $opt";;
        esac
    done
    nr_safe_iface "$iface" || nr_die 'Interface required'
    nr_cidr "$addr" || nr_die 'Static CIDR required'
    nr_ipv4 "$gw" || nr_die 'Gateway required'
    nr_gateway_onlink "$addr" "$gw" || nr_die 'Only an on-link gateway is supported for automatic bridge migration'
    [[ -d /sys/class/net/$iface ]] || nr_die 'Physical interface does not exist'
    local out=${STATE}/interfaces.proposed
    mkdir -p "$STATE"
    cat > "$out" <<EOF_NETWORK
# Review provider-specific routing before use! DO NOT apply over SSH without rollback.
auto lo
iface lo inet loopback

auto $iface
iface $iface inet manual

auto vmbr0
iface vmbr0 inet static
    address $addr
    gateway $gw
    bridge-ports $iface
    bridge-stp off
    bridge-fd 0
EOF_NETWORK
    nr_log "Generated $out; no network changes were applied."
}

BRIDGE_TIMER=/etc/systemd/system/nokvm-bridge-rollback.timer
BRIDGE_BOOT_TIMER=/etc/systemd/system/nokvm-bridge-rollback-boot.timer
BRIDGE_SERVICE=/etc/systemd/system/nokvm-bridge-rollback.service
BRIDGE_BACKEND=/usr/local/sbin/nokvm-bridge-rollback
BRIDGE_CONF=/etc/network/interfaces

bridge_system_checks() {
    check
    nr_require ip; nr_require ifreload; nr_require systemd-run
    nr_require flock; nr_require systemctl; nr_require install
    [[ -f $BRIDGE_CONF && ! -L $BRIDGE_CONF ]] || nr_die 'interfaces must be a normal file'
    [[ -s $STATE/interfaces.proposed ]] || nr_die 'Create bridge-plan first'
    [[ ! -e $STATE/bridge.pending ]] || nr_die 'Bridge transaction already pending'
    [[ $(systemctl is-enabled networking.service) == enabled ]] || nr_die 'networking.service is not enabled'
    # Only a simple ifupdown physical uplink can be safely converted.
    # Caller must migrate custom routes, VLAN, bonds and other services manually.
    if grep -Eiq '^[[:space:]]*(source|source-directory|bridge-|bond-|vlan-|post-up|pre-up|up|down)[[:space:]]' "$BRIDGE_CONF"; then
        nr_die 'Complex interfaces configuration: review manually'
    fi
    if ip -4 rule show | grep -Ev '^(0:|32766:|32767:)' | grep -q .; then
        nr_die 'Policy routing detected'
    fi
    local count
    count=$(ip -4 route show default | wc -l)
    (( count == 1 )) || nr_die 'Expected one default route'
}

bridge_extract() {
    # Candidate was generated by us; reject arbitrary content, not shell-eval.
    BR_IFACE=$(awk '$1=="bridge-ports"{print $2}' "$STATE/interfaces.proposed")
    BR_ADDRESS=$(awk '$1=="address"{print $2}' "$STATE/interfaces.proposed")
    BR_GATEWAY=$(awk '$1=="gateway"{print $2}' "$STATE/interfaces.proposed")
    nr_safe_iface "$BR_IFACE" || nr_die 'Invalid planned uplink'
    nr_cidr "$BR_ADDRESS" || nr_die 'Invalid planned address'
    nr_ipv4 "$BR_GATEWAY" || nr_die 'Invalid planned gateway'
    [[ -e /sys/class/net/$BR_IFACE/device ]] || nr_die 'Uplink is not physical'
}

bridge_check_current() {
    bridge_extract
    ip -4 -o addr show dev "$BR_IFACE" scope global | awk '{print $4}' | grep -Fxq "$BR_ADDRESS" ||
        nr_die 'Planned IP does not match live physical NIC'
    ip -4 route show default | grep -Eq "^default via ${BR_GATEWAY//./\.} dev $BR_IFACE( |$)" ||
        nr_die 'Planned gateway does not match live route'
}

bridge_install_guard() {
    local timeout=$1
    install -m 755 "$BASE/targets/proxmox-bridge-rollback.sh" "$BRIDGE_BACKEND"
    install -d -m 755 /usr/local/lib/nokvm
    install -m 644 "$BASE/lib/bridge.sh" /usr/local/lib/nokvm/bridge.sh
    cat > "$BRIDGE_SERVICE" <<'SERVICE'
[Unit]
Description=Restore network after unconfirmed nokvm Proxmox bridge change
ConditionPathExists=/var/lib/nokvm-reinstall/proxmox/bridge.pending
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nokvm-bridge-rollback
SERVICE
    cat > "$BRIDGE_TIMER" <<TIMER
[Unit]
Description=Safety rollback timer for nokvm Proxmox bridge

[Timer]
OnActiveSec=${timeout}s
Unit=nokvm-bridge-rollback.service

[Install]
WantedBy=timers.target
TIMER
    # A separate boot timer is ENABLED (not started) now. Starting an
    # OnBootSec timer late in an already running system would fire immediately.
    # It is intended to run only after a reboot during a pending transaction.
    cat > "$BRIDGE_BOOT_TIMER" <<'BOOTTIMER'
[Unit]
Description=Restore unconfirmed nokvm bridge after an unexpected reboot

[Timer]
OnBootSec=60s
Unit=nokvm-bridge-rollback.service

[Install]
WantedBy=timers.target
BOOTTIMER
    systemctl daemon-reload
    systemctl enable nokvm-bridge-rollback-boot.timer
    systemctl enable --now nokvm-bridge-rollback.timer
    systemctl is-enabled --quiet nokvm-bridge-rollback-boot.timer || nr_die 'Boot rollback timer not enabled'
    systemctl is-active --quiet nokvm-bridge-rollback.timer || nr_die 'Rollback timer not active; refusing network change'
}

bridge_apply() {
    local timeout=180
    while (($#)); do
        case "$1" in
            --timeout) timeout=${2:?}; shift 2;;
            *) nr_die "Unknown bridge-apply option: $1";;
        esac
    done
    [[ $timeout =~ ^[0-9]+$ ]] && (( timeout >= 60 && timeout <= 3600 )) || nr_die 'Timeout must be 60-3600 seconds'
    bridge_system_checks
    bridge_check_current
    [[ -n ${SSH_CONNECTION:-} ]] || nr_die 'Apply requires an active SSH session; no console auto-apply'
    nr_confirm_isolate
    nr_confirm 'APPLY BRIDGE vmbr0' || nr_die 'Confirmation declined'
    install -d -m 700 "$STATE"
    exec 9>/run/nokvm-bridge.lock
    flock -x 9
    [[ ! -e $STATE/bridge.pending ]] || nr_die 'Already pending'
    cp -p "$BRIDGE_CONF" "$STATE/interfaces.before"
    printf '%s\n' "$SSH_CONNECTION" > "$STATE/bridge.initial-ssh"
    printf '%s\n' "$BR_ADDRESS" > "$STATE/bridge.expected-ip"
    printf '%s\n' "$BR_GATEWAY" > "$STATE/bridge.expected-gateway"
    # Pending marker exists before enabling the guard; never modify network
    # unless rollback watchdog is confirmed alive.
    printf 'pending\n' > "$STATE/bridge.pending"
    if ! bridge_install_guard "$timeout"; then
        rm -f "$STATE/bridge.pending"
        nr_die 'Could not schedule rollback'
    fi
    install -m 644 "$STATE/interfaces.proposed" "${BRIDGE_CONF}.nokvm-next"
    mv -f "${BRIDGE_CONF}.nokvm-next" "$BRIDGE_CONF"
    nr_warn "Bridge is changing now; reconnect via a NEW SSH session and run bridge-confirm within $timeout seconds"
    flock -u 9
    mkdir -p /run/network
    if ! ifreload -a; then
        nr_warn 'ifreload failed; rolling back immediately'
        "$BRIDGE_BACKEND"
        nr_die 'Bridge apply failed; rollback attempted'
    fi
    printf 'applied\n' > "$STATE/bridge.status"
}

bridge_confirm() {
    check
    nr_require ip; nr_require flock; nr_require systemctl
    # Never hold the watchdog lock while waiting for an operator.
    nr_confirm_isolate
    nr_confirm 'CONFIRM BRIDGE CONNECTIVITY' || nr_die 'Confirmation declined'
    exec 9>/run/nokvm-bridge.lock
    flock -x 9
    [[ -s $STATE/bridge.pending ]] || nr_die 'No bridge transaction pending'
    [[ -n ${SSH_CONNECTION:-} ]] || nr_die 'Confirmation must originate from a fresh SSH connection'
    [[ $SSH_CONNECTION != "$(cat "$STATE/bridge.initial-ssh")" ]] || nr_die 'Use a NEW SSH connection, not the one that applied changes'
    local address gateway
    address=$(cat "$STATE/bridge.expected-ip")
    gateway=$(cat "$STATE/bridge.expected-gateway")
    ip -4 -o addr show dev vmbr0 scope global | awk '{print $4}' | grep -Fxq "$address" || nr_die 'IP not present on vmbr0'
    ip -4 route show default | grep -Eq "^default via ${gateway//./\.} dev vmbr0( |$)" || nr_die 'Default route not on vmbr0'
    # Delete marker first: timer firing after this point cannot restore.
    rm -f "$STATE/bridge.pending"
    printf 'confirmed\n' > "$STATE/bridge.status"
    systemctl disable --now nokvm-bridge-rollback.timer nokvm-bridge-rollback-boot.timer || nr_warn 'Could not disable idle timers'
    nr_log 'New SSH session and live vmbr0 verified; rollback canceled.'
}

bridge_rollback() {
    nr_root
    nr_require flock
    "$BRIDGE_BACKEND"
    systemctl disable --now nokvm-bridge-rollback.timer nokvm-bridge-rollback-boot.timer || :
    nr_log 'Rollback requested; verify SSH/network now.'
}

bridge_status() {
    check
    if [[ -f $STATE/bridge.pending ]]; then echo 'Bridge rollback: PENDING (will revert unless confirmed)'
    elif [[ -f $STATE/bridge.status ]]; then printf 'Bridge status: '; cat "$STATE/bridge.status"
    else echo 'Bridge status: not started'; fi
    systemctl list-timers --all 'nokvm-bridge-rollback*.timer' --no-pager || :
}

cmd=${1:-help}; shift || :
case "$cmd" in
    check) check;;
    prepare-kernel) prepare_kernel;;
    install) install_pve;;
    verify) verify;;
    bridge-plan) bridge_plan "$@";;
    bridge-apply) bridge_apply "$@";;
    bridge-confirm) bridge_confirm;;
    bridge-rollback) bridge_rollback;;
    bridge-status) bridge_status;;
    help|-h|--help) usage;;
    *) usage; exit 2;;
esac
