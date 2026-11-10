#!/usr/bin/env bash
# Read-only GRUB detection plus managed one-shot boot functions.
# shellcheck shell=bash
nr_boot_secureboot() {
    [[ -d /sys/firmware/efi ]] || { printf 'not-applicable\n'; return; }
    local result f
    if command -v mokutil >/dev/null; then
        result=$(mokutil --sb-state 2>/dev/null || true)
        case $result in *enabled*) echo enabled; return;; *disabled*) echo disabled; return;; esac
    fi
    for f in /sys/firmware/efi/efivars/SecureBoot-*; do
        [[ -f $f ]] || continue
        case $(od -An -t u1 -j4 -N1 "$f" 2>/dev/null | tr -d ' ') in
            0) echo disabled; return;; 1) echo enabled; return;;
        esac
    done
    echo unknown
}
nr_boot_cfg() {
    local p
    if [[ -d /sys/firmware/efi && -e /etc/grub2-efi.cfg ]]; then
        p=$(readlink -f /etc/grub2-efi.cfg)
        [[ -f $p ]] && { printf '%s\n' "$p"; return; }
    fi
    for p in /etc/grub2.cfg /boot/grub/grub.cfg /boot/grub2/grub.cfg; do
        [[ -e $p ]] || continue
        p=$(readlink -f "$p")
        [[ -f $p ]] && { printf '%s\n' "$p"; return; }
    done
    nr_die 'Cannot locate grub.cfg'
}
nr_boot_grubenv_safe() {
    local abstraction fstype
    abstraction=$(grub-probe --target=abstraction /boot 2>/dev/null || true)
    fstype=$(findmnt -rn -T /boot -o FSTYPE | head -n1)
    [[ -z $abstraction && $fstype != btrfs && $fstype != zfs ]]
}
nr_boot_cli() {
    local verb=$1 name
    case $verb in
        reboot) for name in grub-reboot grub2-reboot; do command -v "$name" >/dev/null && { echo "$name"; return; }; done;;
        env) for name in grub-editenv grub2-editenv; do command -v "$name" >/dev/null && { echo "$name"; return; }; done;;
    esac
    nr_die "GRUB $verb command unavailable"
}
nr_boot_arm() {
    local entry=$1 expected_cfg=$2 envcmd
    [[ -r $expected_cfg ]] || nr_die "Missing GRUB config: $expected_cfg"
    grep -Fq -- "--id '$entry'" "$expected_cfg" || nr_die 'Missing GRUB entry'
    grep -Fq 'next_entry' "$expected_cfg" || nr_die 'GRUB next_entry handling missing'
    "$(nr_boot_cli reboot)" "$entry"
    envcmd=$(nr_boot_cli env)
    "$envcmd" - list | grep -Fxq "next_entry=$entry" || nr_die 'Failed to verify one-shot entry; do not reboot'
}
nr_boot_disarm() {
    local envcmd
    envcmd=$(nr_boot_cli env)
    "$envcmd" - unset next_entry
    if "$envcmd" - list | grep -q '^next_entry='; then nr_die 'Failed to clear next_entry'; fi
}
nr_boot_generate() {
    local cfg=$1
    if command -v update-grub >/dev/null; then update-grub
    elif command -v grub2-mkconfig >/dev/null; then grub2-mkconfig -o "$cfg"
    elif command -v grub-mkconfig >/dev/null; then grub-mkconfig -o "$cfg"
    else nr_die 'GRUB generator missing'; fi
    if command -v grub-script-check >/dev/null; then grub-script-check "$cfg"
    elif command -v grub2-script-check >/dev/null; then grub2-script-check "$cfg"
    else nr_die 'GRUB syntax checker missing'; fi
}
nr_boot_paths() {
    local dir=$1
    if findmnt -rn -M /boot >/dev/null 2>&1; then echo "/$dir"
    else echo "/boot/$dir"; fi
}
nr_boot_command_pair() {
    local cfg=$1
    if grep -Eq '^[[:space:]]*linuxefi[[:space:]]' "$cfg"; then echo 'linuxefi initrdefi'
    elif grep -Eq '^[[:space:]]*linux16[[:space:]]' "$cfg"; then echo 'linux16 initrd16'
    else echo 'linux initrd'; fi
}
# Atomic replacement of only our marked custom GRUB block. Caller handles restore on failure.
nr_boot_install_entry() {
    local name=$1 entry=$2 kernel=$3 initrd=$4 args=$5 marker=$6
    local cfg uuid prefix pair linux_cmd initrd_cmd tmp custom=/etc/grub.d/40_custom
    cfg=$(nr_boot_cfg)
    uuid=$(grub-probe --target=fs_uuid /boot) || nr_die 'Cannot read /boot UUID'
    [[ $uuid =~ ^[a-zA-Z0-9-]+$ ]] || nr_die 'Unexpected boot filesystem UUID'
    prefix=$(nr_boot_paths "$name")
    pair=$(nr_boot_command_pair "$cfg"); IFS=' ' read -r linux_cmd initrd_cmd <<< "$pair"
    [[ ! -L $custom ]] || nr_die 'Refusing symlinked 40_custom'
    [[ -f $custom ]] || { printf '#!/bin/sh\nexec tail -n +3 $0\n' > "$custom"; chmod 755 "$custom"; }
    tmp=$(mktemp "${custom}.nr.XXXXXXXX")
    awk -v b="# BEGIN $marker" -v e="# END $marker" '
        $0==b {skip=1;next} $0==e {skip=0;next} !skip {print}
    ' "$custom" > "$tmp"
    cat >> "$tmp" <<EOF_ENTRY
# BEGIN $marker
menuentry '$entry' --id '$entry' {
    search --no-floppy --fs-uuid --set=root $uuid
    $linux_cmd $prefix/$kernel $args
    $initrd_cmd $prefix/$initrd
}
# END $marker
EOF_ENTRY
    chmod --reference="$custom" "$tmp"
    local backup
    backup=$(mktemp "${custom}.backup.XXXXXXXX")
    cp -p "$custom" "$backup"
    mv "$tmp" "$custom"
    if ! nr_boot_generate "$cfg" || ! grep -Fq -- "--id '$entry'" "$cfg"; then
        cp -p "$backup" "$custom"
        nr_boot_generate "$cfg" || nr_warn 'GRUB restoration failed; inspect manually'
        rm -f "$backup"
        nr_die 'GRUB generation failed; restored original 40_custom'
    fi
    rm -f "$backup"
}
