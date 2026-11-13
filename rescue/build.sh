#!/usr/bin/env bash
# Assemble a self-contained, offline-bootable Alpine RAM rescue kernel + initramfs.
# All downloads, package installation, keys and network configuration occur BEFORE reboot.
set -Eeuo pipefail
IFS=$'\n\t'
umask 077
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../lib/common.sh
source "$HERE/lib/common.sh"
# shellcheck source=../lib/boot.sh
source "$HERE/lib/boot.sh"
# shellcheck source=../lib/network.sh
source "$HERE/lib/network.sh"

NR_VERSION=3.24.4
NR_BRANCH=v3.24
NR_ARCH=x86_64
NR_SOURCE=https://dl-cdn.alpinelinux.org/alpine
# Side builds (NOKVM_RESCUE_WORK / NOKVM_RESCUE_BOOT) stay off the host
# /boot directory so a static or UEFI test image cannot replace the DHCP
# rescue or rewrite the host GRUB menu.
NR_WORK=${NOKVM_RESCUE_WORK:-/root/nokvm-rescue}
NR_BOOT=${NOKVM_RESCUE_BOOT:-/boot/nokvm-rescue}
NR_HOST_BOOT=/boot/nokvm-rescue
NR_ID=nokvm-alpine-rescue
NR_MODE=static
NR_KEY=
NR_ALLOW_SB=0
NR_OVERRIDE_GRUB=0
NR_OVERRIDE_NETWORK=0
NR_STATE="$NR_WORK/state"
NR_MARKER=nokvm-alpine-rescue
NR_RPM_RUNTIME=
NR_RPM_SHA=
NR_RPM_DISTRO=

usage() {
    cat <<'HELP'
Usage: rescue/build.sh check|prepare|status|arm|disarm|cleanup [options]
  --ssh-key FILE          REQUIRED for prepare; public key (not a private key)
  --rpm-runtime FILE      Optional trusted RPM DNF OCI-exported runtime tar
  --rpm-runtime-sha256 H  Required SHA256 supplied independently
  --rpm-runtime-distro D  almalinux9 or rocky9; must match runtime image
  --network static|dhcp   static clones current IPv4; dhcp still pins NIC MAC
  --interface NAME        Explicit existing uplink (must match primary route)
  --address IP/PREFIX     Static IP override
  --gateway IPv4          Static gateway override
  --dns IPv4              Static DNS override (first server)
  --allow-secure-boot     Override bootloader security check (unsafe)
  --force-network        Override network topology check (unsafe)
  --force-grubenv        Override unsafe GRUB environment checks (unsafe)

Environment:
  NOKVM_RESCUE_WORK       Artifact directory (default /root/nokvm-rescue)
  NOKVM_RESCUE_BOOT       Kernel and initramfs directory (default /boot/nokvm-rescue)
  SOURCE_DATE_EPOCH       Seconds written as every archive member mtime
  NOKVM_RESCUE_HOSTKEY    Existing ed25519 private key to embed (optional)
  NOKVM_RESCUE_ROOT_HASH  SHA-512 crypt hash for root (optional)
A non-default boot directory is a side build: prepare does not edit host GRUB
and arm is refused.
The same operator key, network settings, epoch, host key and root hash produce
the same initramfs. A different host key or network configuration does not.

Commands never reboot, erase, repartition or format any disks.
WARNING: the full rescue kernel/module/rootfs artifact is large; ensure
>=2 GiB RAM and enough free space under /boot before preparing.
HELP
}

cmd=${1:-help}; shift || :
NR_IFACE= NR_ADDRESS= NR_GATEWAY= NR_DNS=
while (($#)); do
    case "$1" in
      --ssh-key) NR_KEY=${2:?}; shift 2;;
      --rpm-runtime) NR_RPM_RUNTIME=${2:?}; shift 2;;
      --rpm-runtime-sha256) NR_RPM_SHA=${2:?}; shift 2;;
      --rpm-runtime-distro) NR_RPM_DISTRO=${2:?}; shift 2;;
      --network) NR_MODE=${2:?}; shift 2;;
      --interface) NR_IFACE=${2:?}; shift 2;;
      --address) NR_ADDRESS=${2:?}; shift 2;;
      --gateway) NR_GATEWAY=${2:?}; shift 2;;
      --dns) NR_DNS=${2:?}; shift 2;;
      --allow-secure-boot) NR_ALLOW_SB=1; shift;;
      --force-network) NR_OVERRIDE_NETWORK=1; shift;;
      --force-grubenv) NR_OVERRIDE_GRUB=1; shift;;
      -h|--help) usage; exit 0;;
      *) nr_die "Unknown option: $1";;
    esac
 done
case $NR_MODE in dhcp|static) ;; *) nr_die 'Network must be static or dhcp';; esac

nr_rescue_uses_host_boot() { [[ $NR_BOOT == "$NR_HOST_BOOT" ]]; }

nr_rescue_dirs() {
    [[ $NR_WORK == /* && $NR_BOOT == /* ]] || nr_die 'Rescue work and boot directories must be absolute'
    [[ $NR_WORK != *..* && $NR_BOOT != *..* ]] || nr_die 'Rescue directories must not contain ..'
    [[ $NR_WORK != "$NR_BOOT" ]] || nr_die 'Rescue work and boot directories must differ'
    [[ ! -L $NR_WORK && ! -L $NR_BOOT ]] || nr_die 'Rescue directories must not be symlinks'
}

check_host() {
    nr_root
    nr_rescue_dirs
    [[ $(uname -m) == x86_64 ]] || nr_die 'x86_64 only'
    local sb
    sb=$(nr_boot_secureboot)
    [[ $sb == disabled || $sb == not-applicable || $NR_ALLOW_SB == 1 ]] || nr_die "Secure Boot state: $sb. Cannot safely stage unsigned rescue."
    nr_require ip; nr_require grub-probe; nr_require sha256sum
    nr_require findmnt
    if [[ $NR_OVERRIDE_GRUB != 1 ]]; then
        nr_boot_grubenv_safe || nr_die 'GRUB environment may not clear next_entry on reboot'
    fi
    local ram_kib boot_mib workspace_mib boot_parent work_parent
    ram_kib=$(awk '/MemTotal:/ {print $2}' /proc/meminfo)
    (( ram_kib >= 2097152 )) || nr_die 'RAM rescue requires >= 2 GiB RAM'
    boot_parent=${NR_BOOT%/*}
    work_parent=${NR_WORK%/*}
    [[ -d $boot_parent && ! -L $boot_parent ]] || nr_die "Boot directory parent is missing: $boot_parent"
    [[ -d $work_parent && ! -L $work_parent ]] || nr_die "Work directory parent is missing: $work_parent"
    boot_mib=$(df -Pm "$boot_parent" | awk 'NR==2 {print $4}')
    workspace_mib=$(df -Pm "$work_parent" | awk 'NR==2 {print $4}')
    (( boot_mib >= 768 && workspace_mib >= 1536 )) || nr_die 'Need >= 768 MiB free for boot artifacts and >= 1.5 GiB workspace'
    nr_network_detect
    if [[ $NR_OVERRIDE_NETWORK != 1 ]]; then
        local active=0 p
        for p in /sys/class/net/*; do
            [[ -e $p/device && -r $p/carrier ]] || continue
            [[ $(cat "$p/carrier" 2>/dev/null) == 1 ]] && active=$((active+1))
        done
        (( active <= 1 )) || nr_die 'Multiple physical NICs with carrier; refused'
    fi
    if [[ -n $NR_IFACE && $NR_IFACE != "$nr_iface" ]]; then nr_die 'Explicit interface must match IPv4 default route'; fi
    NR_IFACE=$nr_iface
    [[ -n $NR_ADDRESS ]] || NR_ADDRESS=$nr_address
    [[ -n $NR_GATEWAY ]] || NR_GATEWAY=$nr_gateway
    [[ -n $NR_DNS ]] || NR_DNS=$nr_dns
    if [[ $NR_MODE == static ]]; then
        nr_cidr "$NR_ADDRESS" || nr_die 'Invalid CIDR'
        nr_ipv4 "$NR_GATEWAY" || nr_die 'Invalid gateway'
        nr_ipv4 "$NR_DNS" || nr_die 'Invalid DNS'
    fi
    NR_MAC=$(cat "/sys/class/net/$NR_IFACE/address")
    [[ $NR_MAC =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || nr_die 'Unexpected NIC MAC'
    printf 'Mode: %s, NIC: %s (%s), Address: %s, Gateway: %s\n' \
        "$NR_MODE" "$NR_IFACE" "$NR_MAC" "${NR_ADDRESS:-DHCP}" "${NR_GATEWAY:-DHCP}"
}

verify_key() {
    [[ -f $NR_KEY && ! -L $NR_KEY ]] || nr_die 'Provide a regular SSH public key file'
    [[ $(wc -l < "$NR_KEY") -eq 1 ]] || nr_die 'Use exactly one SSH public key'
    grep -Eq '^(ssh-ed25519|ecdsa-sha2-nistp256|rsa-sha2-512|rsa-sha2-256|ssh-rsa) [A-Za-z0-9+/=]+' "$NR_KEY" || nr_die 'Invalid SSH public key format'
    nr_require ssh-keygen
    ssh-keygen -lf "$NR_KEY" >/dev/null || nr_die 'SSH key failed structural validation'
}

fetch_base() {
    local root=$1 file="alpine-minirootfs-${NR_VERSION}-${NR_ARCH}.tar.gz" url hash pinned pinfile
    local rel="${NR_SOURCE}/${NR_BRANCH}/releases/${NR_ARCH}"
    pinfile="$HERE/rescue/${file}.sha256"
    [[ -f $pinfile && ! -L $pinfile ]] || nr_die "Missing pinned Alpine checksum: $pinfile"
    pinned=$(awk -v f="$file" '$2==f || $2=="*"f {print $1; exit}' "$pinfile")
    pinned=${pinned,,}
    [[ $pinned =~ ^[a-f0-9]{64}$ ]] || nr_die 'Pinned Alpine checksum is invalid'
    mkdir -p "$NR_WORK/cache"
    url="$rel/$file"
    curl --proto '=https' --tlsv1.2 -fsSL --retry 3 "$url.sha256" -o "$NR_WORK/cache/$file.sha256"
    hash=$(awk -v f="$file" '$2==f || $2=="*"f {print $1; exit}' "$NR_WORK/cache/$file.sha256")
    hash=${hash,,}
    [[ $hash =~ ^[a-f0-9]{64}$ ]] || nr_die 'Alpine release checksum not found'
    [[ $hash == "$pinned" ]] || nr_die 'Alpine mirror checksum does not match the pinned checksum'
    curl --proto '=https' --tlsv1.2 -fsSL --retry 3 "$url" -o "$NR_WORK/cache/$file"
    nr_sha256 "$NR_WORK/cache/$file" "$pinned"
    # Official release tarball. The in-tree pin must match the mirror manifest.
    tar --numeric-owner -xzf "$NR_WORK/cache/$file" -C "$root"
    printf '%s  %s\n' "$pinned" "$file" > "$NR_WORK/alpine-source.sha256"
}

# Drop files whose contents depend on the build clock or the build host.
# Rescue networking rewrites resolv.conf from the saved configuration.
clear_build_residue() {
    local root=$1 dir
    rm -rf "$root/var/cache/apk"/*
    rm -f "$root/var/log/apk.log"
    for dir in "$root/tmp" "$root/run" "$root/var/tmp"; do
        [[ -d $dir ]] || continue
        find "$dir" -mindepth 1 -delete
    done
    printf '# nameserver is written at boot\n' > "$root/etc/resolv.conf"
    chmod 644 "$root/etc/resolv.conf"
}

pack_initramfs() {
    local root=$1 dest=$2 help
    help=$(cpio --help 2>&1 || true)
    [[ $help == *--reproducible* ]] || nr_die 'GNU cpio --reproducible is required'
    if [[ -n ${SOURCE_DATE_EPOCH:-} ]]; then
        [[ $SOURCE_DATE_EPOCH =~ ^[0-9]+$ ]] || nr_die 'SOURCE_DATE_EPOCH must be a non-negative integer'
        find "$root" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +
    fi
    # Sorted names, stable inode numbers and no gzip timestamp.
    (
        cd "$root" || exit 1
        find . -print0 | LC_ALL=C sort -z | cpio --null --quiet --reproducible -o -H newc
    ) | gzip -n -1 > "$dest"
}

stage_rpm_runtime() {
    local root=$1 dest=$1/opt/nokvm/rpm-runtime image_id
    [[ -f $NR_RPM_RUNTIME && ! -L $NR_RPM_RUNTIME ]] || nr_die 'Invalid --rpm-runtime file'
    [[ $NR_RPM_DISTRO == almalinux9 || $NR_RPM_DISTRO == rocky9 ]] || nr_die 'Invalid --rpm-runtime-distro'
    nr_sha256 "$NR_RPM_RUNTIME" "$NR_RPM_SHA"
    # Refuse path traversal/absolute entries before extraction. The trusted
    # OCI image + supplied SHA is the remaining supply-chain boundary.
    if tar -tf "$NR_RPM_RUNTIME" | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
        nr_die 'Unsafe tar paths in RPM runtime'
    fi
    mkdir -p "$dest"
    tar --numeric-owner -xf "$NR_RPM_RUNTIME" -C "$dest"
    [[ -x $dest/usr/bin/dnf && -r $dest/etc/os-release ]] || nr_die 'RPM runtime missing dnf or os-release'
    image_id=$(sed -n 's/^ID=//p' "$dest/etc/os-release" | head -n1 | tr -d '"')
    case "$NR_RPM_DISTRO:$image_id" in
        almalinux9:almalinux|rocky9:rocky) ;;
        *) nr_die "RPM runtime ID $image_id does not match $NR_RPM_DISTRO";;
    esac
    printf '%s  rpm-runtime.tar\n' "$NR_RPM_SHA" > "$NR_WORK/rpm-runtime.sha256"
    nr_log "Embedded $NR_RPM_DISTRO DNF runtime (uncompressed; verify sufficient RAM)"
}

build_alpine() {
    local root="$NR_WORK/rootfs" kernel size total mib
    nr_require curl; nr_require tar; nr_require cpio; nr_require gzip; nr_require openssl; nr_require chroot
    nr_require ssh-keygen
    verify_key
    [[ ! -e "$NR_STATE" ]] || nr_die 'Rescue already prepared; cleanup before a new build'
    [[ ! -e "$NR_WORK/rootfs" ]] || nr_die 'Incomplete previous rescue build exists; run cleanup first' 
    mkdir -p "$NR_WORK" "$NR_BOOT"
    chmod 700 "$NR_WORK" "$NR_BOOT"
    root="$NR_WORK/rootfs"
    mkdir -p "$root"
    fetch_base "$root"
    rm -f "$root/etc/resolv.conf"
    install -m 644 /etc/resolv.conf "$root/etc/resolv.conf"
    printf '%s\n' "${NR_SOURCE}/${NR_BRANCH}/main" "${NR_SOURCE}/${NR_BRANCH}/community" > "$root/etc/apk/repositories"
    # Alpine's apk verifies repository APKINDEX and package signatures with its trusted keys.
    # linux-firmware-none satisfies linux-lts' virtual firmware dependency without
    # packing every firmware blob into the initramfs. e1000, igb, and virtio do
    # not need those blobs; a NIC that does will fail the later boot test.
    # zstd is required to unpack Ubuntu 24.04 packages during debootstrap.
    local apk_log=$NR_WORK/apk-add.log apk_rc
    set +e
    chroot "$root" /sbin/apk --no-cache add \
        alpine-base linux-firmware-none linux-lts openssh iproute2 kmod util-linux \
        e2fsprogs dosfstools parted gptfdisk lvm2 mdadm \
        debootstrap coreutils curl ca-certificates bash tar gzip xz zstd \
        efibootmgr openssl >"$apk_log" 2>&1
    apk_rc=$?
    set -e
    if ! nr_apk_transaction_ok "$apk_rc" "$apk_log"; then
        cat "$apk_log" >&2
        nr_die 'Alpine package installation failed'
    fi
    if [[ $apk_rc -ne 0 ]]; then
        nr_warn 'apk could not apply special file modes (fchmodat2 needs Linux 6.6+); restoring them with chmod'
        nr_log "Restored $(nr_apk_restore_special_modes "$root") special file modes"
    fi
    kernel="$root/boot/vmlinuz-lts"
    [[ -s $kernel && -d "$root/lib/modules" ]] || nr_die 'Alpine kernel and modules were not installed'
    install -m 600 "$kernel" "$NR_BOOT/vmlinuz-lts"
    # Alpine's mkinitfs trigger writes a second initramfs under /boot, and the
    # kernel image is already loaded separately. Leave them out of our archive.
    rm -f "$root"/boot/initramfs-* "$root"/boot/System.map-* "$root"/boot/config-* "$root"/boot/vmlinuz-*
    # Move all workspace-only package caches out of bootable image.
    rm -rf "$root/var/cache/apk"/*
    mkdir -p "$root/usr/local/sbin" "$root/root/.ssh" "$root/etc/nokvm-rescue" "$root/etc/ssh" "$root/run" "$root/tmp"
    install -m 755 "$HERE/rescue/init" "$root/init"
    install -m 755 "$HERE/rescue/network" "$root/usr/local/sbin/nokvm-rescue-network"
    install -m 755 "$HERE/rescue/dhcp-hook" "$root/usr/local/sbin/nokvm-dhcp-hook"
    install -m 755 "$HERE/rescue/verify" "$root/usr/local/sbin/nokvm-rescue"
    install -m 755 "$HERE/bin/nokvm-reinstall" "$root/usr/local/sbin/nokvm-reinstall"
    mkdir -p "$root/usr/local/lib/nokvm/lib" "$root/usr/local/lib/nokvm/targets"
    cp -a "$HERE/lib/"*.sh "$root/usr/local/lib/nokvm/lib/"
    cp -a "$HERE/targets/"*.sh "$root/usr/local/lib/nokvm/targets/"
    printf '%s\n' "NR_NETWORK='$NR_MODE'" "NR_MAC='$NR_MAC'" \
        "NR_ADDRESS='$NR_ADDRESS'" "NR_GATEWAY='$NR_GATEWAY'" "NR_DNS='$NR_DNS'" \
        > "$root/etc/nokvm-rescue/network.conf"
    install -m 600 "$NR_KEY" "$root/root/.ssh/authorized_keys"
    chmod 700 "$root/root" "$root/root/.ssh"
    cat > "$root/etc/ssh/sshd_config" <<'SSHCFG'
Port 22
AddressFamily inet
HostKey /etc/ssh/ssh_host_ed25519_key
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
PermitEmptyPasswords no
AllowTcpForwarding no
X11Forwarding no
AllowAgentForwarding no
UsePAM no
Subsystem sftp internal-sftp
SSHCFG
    if [[ -n ${NOKVM_RESCUE_HOSTKEY:-} ]]; then
        [[ -f $NOKVM_RESCUE_HOSTKEY && ! -L $NOKVM_RESCUE_HOSTKEY ]] || nr_die 'NOKVM_RESCUE_HOSTKEY must be a regular private key'
        [[ -f ${NOKVM_RESCUE_HOSTKEY}.pub && ! -L ${NOKVM_RESCUE_HOSTKEY}.pub ]] || nr_die 'NOKVM_RESCUE_HOSTKEY.pub is missing'
        install -m 600 "$NOKVM_RESCUE_HOSTKEY" "$root/etc/ssh/ssh_host_ed25519_key"
        install -m 644 "${NOKVM_RESCUE_HOSTKEY}.pub" "$root/etc/ssh/ssh_host_ed25519_key.pub"
    else
        ssh-keygen -q -t ed25519 -N '' -f "$root/etc/ssh/ssh_host_ed25519_key"
    fi
    ssh-keygen -lf "$root/etc/ssh/ssh_host_ed25519_key.pub" > "$NR_WORK/rescue-hostkey-fingerprint.txt"
    cp "$root/etc/ssh/ssh_host_ed25519_key.pub" "$NR_WORK/rescue-hostkey.pub"
    # Password SSH is disabled. The default hash is random so it cannot be guessed.
    # A caller who needs a repeatable image supplies the same hash twice.
    local passhash
    if [[ -n ${NOKVM_RESCUE_ROOT_HASH:-} ]]; then
        local hash_re='^\$6\$[A-Za-z0-9./$]{20,140}$'
        [[ $NOKVM_RESCUE_ROOT_HASH =~ $hash_re ]] || nr_die 'NOKVM_RESCUE_ROOT_HASH must be one SHA-512 crypt hash'
        [[ $NOKVM_RESCUE_ROOT_HASH != *:* && $NOKVM_RESCUE_ROOT_HASH != *[[:space:]]* ]] || nr_die 'NOKVM_RESCUE_ROOT_HASH must be one SHA-512 crypt hash'
        passhash=$NOKVM_RESCUE_ROOT_HASH
    else
        local random
        random=$(openssl rand -hex 32)
        passhash=$(printf '%s' "$random" | openssl passwd -6 -stdin)
        unset random
    fi
    sed -i "s|^root:[^:]*:|root:${passhash}:|" "$root/etc/shadow"
    chmod 600 "$root/etc/shadow"
    if [[ -n $NR_RPM_RUNTIME || -n $NR_RPM_SHA || -n $NR_RPM_DISTRO ]]; then
        stage_rpm_runtime "$root"
    fi
    # Never bundle old host mounts, OS secrets, or the downloaded tarball.
    # cpio's newc format is supported by the Linux kernel initramfs unpacker.
    clear_build_residue "$root"
    pack_initramfs "$root" "$NR_BOOT/initramfs-rescue.gz"
    nr_require sha256sum
    (cd "$NR_BOOT" && sha256sum vmlinuz-lts initramfs-rescue.gz) > "$NR_WORK/boot.sha256"
    size=$(stat -c '%s' "$NR_BOOT/initramfs-rescue.gz")
    total=$(awk '/MemTotal:/ {print $2}' /proc/meminfo)
    mib=$((size / 1048576))
    (( total > size/1024 * 3 )) || nr_die 'Too little RAM for the generated rescue image (need > 3x its compressed size)'
    local uncompressed_kib available_kib
    uncompressed_kib=$(du -sk "$root" | awk '{print $1}')
    available_kib=$(awk '/MemAvailable:/ {print $2}' /proc/meminfo)
    (( available_kib > uncompressed_kib * 2 + 524288 )) || nr_die 'Not enough RAM for expanded initramfs and installer headroom'
    nr_log "Rescue initramfs: ${mib} MiB compressed. Verify full RAM headroom manually."
}

prepare() {
    check_host
    build_alpine
    if nr_rescue_uses_host_boot; then
        nr_boot_install_entry 'nokvm-rescue' "$NR_ID" 'vmlinuz-lts' 'initramfs-rescue.gz' 'rdinit=/init' "$NR_MARKER"
    else
        nr_log 'Side build: host GRUB was not modified and this image cannot be armed'
    fi
    {
        printf 'version=%q\n' "$NR_VERSION"
        printf 'mode=%q\n' "$NR_MODE"
        printf 'mac=%q\n' "$NR_MAC"
        printf 'expected_ip=%q\n' "${NR_ADDRESS%/*}"
        printf 'prepared_at=%q\n' "$(date -u +%FT%TZ)"
    } > "$NR_STATE"
    nr_log 'PREPARED: nothing rebooted or partitioned. Read host key fingerprint and review status before arm.'
    cat "$NR_WORK/rescue-hostkey-fingerprint.txt"
}
status() {
    nr_root
    printf 'Rescue prepared: %s\n' "$([[ -f $NR_STATE ]] && echo yes || echo no)"
    printf 'Rescue kernel: %s\n' "$([[ -s $NR_BOOT/vmlinuz-lts ]] && echo yes || echo no)"
    printf 'Rescue initramfs: %s\n' "$([[ -s $NR_BOOT/initramfs-rescue.gz ]] && echo yes || echo no)"
    if [[ -f $NR_WORK/rescue-hostkey-fingerprint.txt ]]; then
        printf 'SSH host key: '; cat "$NR_WORK/rescue-hostkey-fingerprint.txt"
    fi
    local envcmd=$(nr_boot_cli env)
    "$envcmd" - list || :
}
arm() {
    nr_root
    nr_rescue_dirs
    nr_rescue_uses_host_boot || nr_die 'Refusing to arm a rescue that is not staged in /boot/nokvm-rescue'
    [[ -r $NR_STATE && -r $NR_WORK/boot.sha256 ]] || nr_die 'Rescue not prepared'
    [[ $(nr_boot_secureboot) != enabled || $NR_ALLOW_SB == 1 ]] || nr_die 'Secure Boot enabled'
    [[ $NR_OVERRIDE_GRUB == 1 ]] || nr_boot_grubenv_safe || nr_die 'Unsafe GRUB environment'
    (cd "$NR_BOOT" && sha256sum -c "$NR_WORK/boot.sha256") || nr_die 'Boot files changed'
    nr_boot_arm "$NR_ID" "$(nr_boot_cfg)"
    nr_log 'ARMED (one-shot only). Reboot manually only after reviewing the hardware and SSH details.'
}
cleanup() {
    nr_root
    nr_rescue_dirs
    local file=/etc/grub.d/40_custom cfg tmp
    if nr_rescue_uses_host_boot; then
    nr_boot_disarm
    if [[ -f $file ]]; then
        tmp=$(mktemp "${file}.XXXXXXXX")
        awk -v b="# BEGIN $NR_MARKER" -v e="# END $NR_MARKER" \
            '$0==b {skip=1;next} $0==e {skip=0;next} !skip {print}' "$file" > "$tmp"
        chmod --reference="$file" "$tmp"
        mv "$tmp" "$file"
        cfg=$(nr_boot_cfg)
        nr_boot_generate "$cfg"
    fi
    fi
    rm -rf -- "$NR_BOOT" "$NR_WORK"
    if nr_rescue_uses_host_boot; then
        nr_log 'Removed only nokvm-rescue files and managed GRUB entry'
    else
        nr_log 'Removed side-build rescue files. Host GRUB was not modified'
    fi
}
case $cmd in
    check) check_host;;
    prepare) prepare;;
    status) status;;
    arm) arm;;
    disarm) nr_root; nr_boot_disarm;;
    cleanup) cleanup;;
    help|-h|--help) usage;;
    *) usage; exit 2;;
esac
