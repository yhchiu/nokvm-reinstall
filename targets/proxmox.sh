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
Bridge-plan only creates a candidate config, never applies it remotely.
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

cmd=${1:-help}; shift || :
case "$cmd" in
    check) check;;
    prepare-kernel) prepare_kernel;;
    install) install_pve;;
    verify) verify;;
    bridge-plan) bridge_plan "$@";;
    help|-h|--help) usage;;
    *) usage; exit 2;;
esac
