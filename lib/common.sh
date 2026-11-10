#!/usr/bin/env bash
# Shared, non-destructive validation and logging helpers.
# shellcheck shell=bash

nr_log() { printf '[+] %s\n' "$*" >&2; }
nr_warn() { printf '[!] %s\n' "$*" >&2; }
nr_die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
nr_require() { command -v "$1" >/dev/null 2>&1 || nr_die "Missing command: $1"; }
nr_root() { (( EUID == 0 )) || nr_die 'Run as root'; }
nr_ipv4() {
    local ip=$1 octet
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    local IFS=.
    for octet in $ip; do
        (( 10#$octet <= 255 )) || return 1
    done
}
nr_prefix_netmask() {
    local bits=$1 part out= i
    [[ $bits =~ ^([0-9]|[12][0-9]|3[012])$ ]] || return 1
    for i in 1 2 3 4; do
        if (( bits >= 8 )); then part=255; bits=$((bits-8))
        elif (( bits == 0 )); then part=0
        else part=$((256 - (1 << (8-bits)))); bits=0; fi
        out+=${out:+.}$part
    done
    printf '%s\n' "$out"
}
nr_ipv4_int() {
    nr_ipv4 "$1" || return 1
    local a b c d
    local IFS=.
    read -r a b c d <<< "$1"
    printf '%u\n' "$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))"
}
nr_gateway_onlink() {
    nr_cidr "$1" && nr_ipv4 "$2" || return 1
    local address=${1%/*} prefix=${1#*/} a g mask
    (( prefix >= 1 && prefix <= 30 )) || return 1
    a=$(nr_ipv4_int "$address") || return 1
    g=$(nr_ipv4_int "$2") || return 1
    mask=$(( (0xffffffff << (32-prefix)) & 0xffffffff ))
    (( (a & mask) == (g & mask) && a != g ))
}
nr_cidr() {
    local addr=${1%/*} prefix=${1#*/}
    [[ $1 == */* ]] && nr_ipv4 "$addr" && nr_prefix_netmask "$prefix" >/dev/null
}
nr_safe_mac() { [[ $1 =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]]; }
nr_target_link() {
    local root=$1 iface=$2 mac=$3
    nr_safe_iface "$iface" && nr_safe_mac "$mac" || nr_die 'Invalid MAC/interface for target link'
    install -d -m 755 "$root/etc/systemd/network"
    cat > "$root/etc/systemd/network/10-nokvm-uplink.link" <<EOF_LINK
[Match]
MACAddress=$mac

[Link]
Name=$iface
EOF_LINK
}
nr_safe_iface() { [[ $1 =~ ^[a-zA-Z0-9_.:-]{1,15}$ && $1 != *..* ]]; }
nr_confirm() {
    # Never accept just -y for overwriting a target disk.
    local expected=$1 response
    printf 'Type exactly "%s" to continue: ' "$expected" >&2
    IFS= read -r response </dev/tty || return 1
    [[ $response == "$expected" ]]
}
nr_sha256() {
    local file=$1 sum=$2 actual
    [[ $sum =~ ^[a-fA-F0-9]{64}$ ]] || nr_die 'Invalid SHA256 format'
    actual=$(sha256sum "$file" | awk '{print $1}')
    [[ $actual == "$sum" ]] || nr_die "SHA256 mismatch: $file"
}
nr_abs_existing_dir() {
    [[ -d $1 && $1 == /* && ! -L $1 ]] || nr_die "Expected absolute existing non-symlink directory: $1"
    readlink -f -- "$1"
}
