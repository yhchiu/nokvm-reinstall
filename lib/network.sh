#!/usr/bin/env bash
# Restricted IPv4 extraction for GRUB-rescue staging.
# shellcheck shell=bash
nr_network_detect() {
    local line count
    mapfile -t nr_routes < <(ip -4 route show default)
    (( ${#nr_routes[@]} == 1 )) || nr_die 'Require exactly one IPv4 default route'
    line=${nr_routes[0]}
    nr_iface=$(awk '{for (i=1;i<=NF;i++) if ($i=="dev") print $(i+1)}' <<< "$line")
    nr_gateway=$(awk '{for (i=1;i<=NF;i++) if ($i=="via") print $(i+1)}' <<< "$line")
    nr_safe_iface "$nr_iface" || nr_die 'Invalid uplink interface'
    [[ -n $nr_gateway ]] && nr_ipv4 "$nr_gateway" || nr_die 'Unsupported non-gateway default route'
    mapfile -t nr_addrs < <(ip -4 -o addr show dev "$nr_iface" scope global | awk '{print $4}')
    (( ${#nr_addrs[@]} == 1 )) || nr_die 'Require exactly one global IPv4 address'
    nr_address=${nr_addrs[0]}
    nr_cidr "$nr_address" || nr_die 'Invalid detected CIDR'
    nr_dns=$(awk '$1=="nameserver" && $2 !~ /^127\./ {print $2; exit}' /etc/resolv.conf)
    # A resolved stub such as 127.0.0.53 is not portable to RAM rescue.
    # Caller may supply --dns; DHCP does not need a preconfigured resolver.
    if [[ -n $nr_dns ]]; then nr_ipv4 "$nr_dns" || nr_dns=; fi
    (( $(ip -4 rule show | awk '$1!="0:"&&$1!="32766:"&&$1!="32767:"{n++}END{print n+0}') == 0 )) || nr_die 'Policy routing is unsupported'
    [[ -e /sys/class/net/$nr_iface/device ]] || nr_die 'Virtual network uplink unsupported'
}
