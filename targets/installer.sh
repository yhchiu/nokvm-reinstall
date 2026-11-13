#!/usr/bin/env bash
# Target adapters operate on a user-mounted filesystem in the RAM rescue.
# They NEVER format/partition. BIOS/EFI bootloader installation requires a second gate.
set -Eeuo pipefail
IFS=$'\n\t'
umask 077
BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
if [[ ! -e "$BASE/lib/common.sh" ]]; then BASE=/usr/local/lib/nokvm; fi
# shellcheck source=../lib/common.sh
source "$BASE/lib/common.sh"
# shellcheck source=rpm.sh
source "$BASE/targets/rpm.sh"

cmd=${1:-help}; shift || :
DISTRO= ROOT_DIR= DISK= HOSTNAME= MODE=dhcp IFACE= ADDRESS= GATEWAY= DNS= SSH_KEY= MAC= EFI=0
while (($#)); do
    case "$1" in
        --distro) DISTRO=${2:?}; shift 2;;
        --root) ROOT_DIR=${2:?}; shift 2;;
        --disk) DISK=${2:?}; shift 2;;
        --hostname) HOSTNAME=${2:?}; shift 2;;
        --ssh-key) SSH_KEY=${2:?}; shift 2;;
        --mac) MAC=${2:?}; shift 2;;
        --network) MODE=${2:?}; shift 2;;
        --interface) IFACE=${2:?}; shift 2;;
        --address) ADDRESS=${2:?}; shift 2;;
        --gateway) GATEWAY=${2:?}; shift 2;;
        --dns) DNS=${2:?}; shift 2;;
        --efi) EFI=1; shift;;
        -h|--help) cmd=help; shift;;
        *) nr_die "Unknown option: $1";;
    esac
 done

release_for() {
    case "$1" in
        debian13) printf 'trixie https://deb.debian.org/debian linux-image-amd64\n';;
        ubuntu2404) printf 'noble https://archive.ubuntu.com/ubuntu linux-generic\n';;
        almalinux9) printf '9 - -\n';;
        rocky9) printf '9 - -\n';;
        *) nr_die "Unsupported target: $1";;
    esac
}

usage() {
    cat <<'HELP'
Usage:
  nokvm-reinstall target list
  nokvm-reinstall target plan --distro debian13|ubuntu2404|almalinux9|rocky9
  nokvm-reinstall target bootstrap --distro debian13|ubuntu2404|almalinux9|rocky9 --root /mnt/target \
      --hostname host.example --ssh-key /root/your.pub --interface eno1 [--mac MAC] \
      [--network dhcp|static --address IP/CIDR --gateway IP --dns IP]
  nokvm-reinstall target finalize --distro debian13|ubuntu2404|almalinux9|rocky9 --root /mnt/target \
      --disk /dev/sda [--efi]
  nokvm-reinstall target verify --root /mnt/target

Disk partitioning and filesystem mounting are manual. `bootstrap` writes the
mounted target FS; `finalize` installs GRUB on the explicit disk. Both require
typed confirmation, with no --yes bypass. Do not call finalize until verified.

AlmaLinux/Rocky need a distro-matched verified RPM runtime staged before
rescue boot. RPM finalization and boot are NOT yet hardware validated.
HELP
}

validate_target() {
    nr_root
    [[ -n $ROOT_DIR ]] || nr_die '--root is required'
    ROOT_DIR=$(nr_abs_existing_dir "$ROOT_DIR")
    [[ $ROOT_DIR != / && $ROOT_DIR != /boot && $ROOT_DIR != /root ]] || nr_die 'Target path is unsafe'
    local source fstype
    source=$(findmnt -rn -M "$ROOT_DIR" -o SOURCE) || nr_die 'Target must be a mounted block filesystem'
    fstype=$(findmnt -rn -M "$ROOT_DIR" -o FSTYPE) || nr_die 'Cannot inspect target filesystem'
    [[ -n $source && $source == /dev/* && $fstype == ext4 ]] || nr_die 'Target must be a mounted block filesystem'
    [[ ! -L $ROOT_DIR/etc ]] || nr_die 'Target /etc symlink is unsafe'
    nr_require blkid; nr_require findmnt; nr_require lsblk
}

require_empty_target() {
    # Prevent writes through a pre-existing malicious symlink tree or an
    # accidental mount of a volume containing important existing files.
    if [[ -e $ROOT_DIR/lost+found ]]; then
        [[ -d $ROOT_DIR/lost+found && ! -L $ROOT_DIR/lost+found ]] || nr_die 'Unexpected lost+found entry'
    fi
    if find "$ROOT_DIR" -mindepth 1 -maxdepth 1 ! -name lost+found -print -quit | grep -q .; then
        nr_die 'Target filesystem is not empty; bootstrap requires a freshly formatted ext4 volume'
    fi
}

validate_options() {
    [[ $HOSTNAME =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}$ ]] || nr_die 'Invalid hostname'
    nr_safe_iface "$IFACE" || nr_die 'Invalid target interface'
    if [[ -z $MAC && -r /sys/class/net/$IFACE/address ]]; then
        MAC=$(cat "/sys/class/net/$IFACE/address")
    fi
    nr_safe_mac "$MAC" || nr_die 'Target NIC MAC is required to preserve interface naming across kernels; supply --mac'
    case "$MODE" in
        dhcp) ;;
        static)
            nr_cidr "$ADDRESS" || nr_die 'Invalid IPv4 CIDR'
            nr_ipv4 "$GATEWAY" || nr_die 'Invalid gateway'
            nr_ipv4 "$DNS" || nr_die 'Invalid DNS'
            nr_gateway_onlink "$ADDRESS" "$GATEWAY" || nr_die 'Static gateway must be on-link';;
        *) nr_die 'Unsupported network mode';;
    esac
    [[ -f $SSH_KEY && ! -L $SSH_KEY ]] || nr_die '--ssh-key must reference a public key file'
    [[ $(wc -l < "$SSH_KEY") -eq 1 ]] || nr_die 'Exactly one public key required'
    ssh-keygen -lf "$SSH_KEY" >/dev/null || nr_die 'Invalid SSH public key'
}

prepare_target_mounts() {
    local dir=$1
    mkdir -p "$dir"/{proc,sys,dev,run,dev/pts}
    mount --bind /dev "$dir/dev"
    mount --bind /dev/pts "$dir/dev/pts"
    mount -t proc proc "$dir/proc"
    # A plain --bind of /sys does not carry the efivarfs submount. EFI
    # grub-install needs that filesystem inside the chroot.
    mount --bind /sys "$dir/sys"
    if mountpoint -q /sys/firmware/efi/efivars; then
        mkdir -p "$dir/sys/firmware/efi/efivars"
        mount --bind /sys/firmware/efi/efivars "$dir/sys/firmware/efi/efivars"
    fi
}
cleanup_target_mounts() {
    local dir=$1 path mounts
    for path in sys/firmware/efi/efivars run sys proc dev/pts dev; do
        if mountpoint -q "$dir/$path"; then umount "$dir/$path" || nr_warn "Could not unmount $dir/$path"; fi
    done
    # os-prober and dracut can leave extra mounts. Do not unmount dir itself.
    if command -v findmnt >/dev/null; then
        mounts=$(findmnt -rn -o TARGET | awk -v p="$dir/" 'index($0, p)==1 { print length($0), $0 }' | sort -nr | cut -d' ' -f2-)
        for path in $mounts; do
            umount "$path" || nr_warn "Could not unmount $path"
        done
    fi
}

# The rescue only configures IPv4. Debian apt follows AAAA answers first, which
# fails on IPv4-only links (including QEMU user-net) and looks like a DNS error.
target_apt() {
    DEBIAN_FRONTEND=noninteractive chroot "$ROOT_DIR" /usr/bin/apt-get \
        -o Acquire::ForceIPv4=true \
        -o Acquire::Retries=5 \
        -o Acquire::http::Timeout=30 \
        -o Acquire::https::Timeout=30 \
        -o Acquire::Queue-Mode=access \
        "$@"
}

set_network() {
    local dir=$1
    mkdir -p "$dir/etc/network"
    {
        printf 'auto lo\niface lo inet loopback\n\n'
        printf 'auto %s\n' "$IFACE"
        if [[ $MODE == dhcp ]]; then
            printf 'iface %s inet dhcp\n' "$IFACE"
        else
            printf 'iface %s inet static\n' "$IFACE"
            printf '    address %s\n' "$ADDRESS"
            printf '    gateway %s\n' "$GATEWAY"
        fi
    } > "$dir/etc/network/interfaces"
    if [[ $MODE == static ]]; then
        printf 'nameserver %s\n' "$DNS" > "$dir/etc/resolv.conf"
    fi
}

bootstrap() {
    validate_target
    require_empty_target
    local release mirror kernel source
    case "$DISTRO" in debian13|ubuntu2404|almalinux9|rocky9) ;; *) nr_die 'Unsupported bootstrap distro';; esac
    validate_options
    if [[ $DISTRO == almalinux9 || $DISTRO == rocky9 ]]; then nr_rpm_bootstrap; return; fi
    nr_require debootstrap; nr_require chroot; nr_require mount; nr_require umount; nr_require ssh-keygen; nr_require openssl
    IFS=' ' read -r release mirror kernel <<< "$(release_for "$DISTRO")"
    source=$(findmnt -rn -M "$ROOT_DIR" -o SOURCE)
    [[ ! -f $ROOT_DIR/etc/os-release ]] || nr_die 'Target already contains an OS; refuse to overwrite'
    nr_confirm_isolate
    nr_confirm "BOOTSTRAP $DISTRO $source" || nr_die 'Confirmation declined'
    nr_log "Bootstrapping $DISTRO on $source (no partitioning/formatting)"
    debootstrap --arch amd64 --variant=minbase "$release" "$ROOT_DIR" "$mirror"
    # Ubuntu keeps ifupdown in universe. The interfaces file written below
    # needs that package, and debootstrap enables main only.
    if [[ $DISTRO == ubuntu2404 ]]; then
        printf 'deb %s %s main universe\n' "$mirror" "$release" > "$ROOT_DIR/etc/apt/sources.list"
    fi
    trap 'cleanup_target_mounts "$ROOT_DIR"' EXIT
    prepare_target_mounts "$ROOT_DIR"
    rm -f -- "$ROOT_DIR/etc/resolv.conf"
    # apt methods run as the unprivileged _apt user. A 0600 resolv.conf,
    # which the rescue creates under umask 077, makes every lookup fail.
    install -m 644 /etc/resolv.conf "$ROOT_DIR/etc/resolv.conf"
    target_apt update
    target_apt install -y \
        "$kernel" initramfs-tools openssh-server ifupdown systemd-sysv ca-certificates sudo \
        grub-common e2fsprogs
    set_network "$ROOT_DIR"
    nr_target_link "$ROOT_DIR" "$IFACE" "$MAC"
    printf '%s\n' "$HOSTNAME" > "$ROOT_DIR/etc/hostname"
    printf '127.0.0.1 localhost\n127.0.1.1 %s\n' "$HOSTNAME" > "$ROOT_DIR/etc/hosts"
    local uuid
    uuid=$(blkid -s UUID -o value "$source")
    [[ -n $uuid ]] || nr_die 'Target root filesystem UUID unavailable'
    printf 'UUID=%s / ext4 defaults 0 1\n' "$uuid" > "$ROOT_DIR/etc/fstab"
    # Set a random, non-empty root password that is NOT recorded or displayed;
    # SSH will only allow public keys. This avoids a locked-account SSH refusal.
    local secret
    secret=$(openssl rand -hex 32)
    printf 'root:%s\n' "$secret" | chroot "$ROOT_DIR" /usr/sbin/chpasswd
    unset secret
    install -d -m 700 "$ROOT_DIR/root/.ssh" "$ROOT_DIR/etc/ssh/sshd_config.d"
    install -m 600 "$SSH_KEY" "$ROOT_DIR/root/.ssh/authorized_keys"
    cat > "$ROOT_DIR/etc/ssh/sshd_config.d/99-nokvm.conf" <<'SSHCONF'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
SSHCONF
    mkdir -p "$ROOT_DIR/run/sshd"
    chroot "$ROOT_DIR" /usr/sbin/sshd -t
    printf '%s\n' "$DISTRO" > "$ROOT_DIR/root/nokvm-target"
    trap - EXIT
    cleanup_target_mounts "$ROOT_DIR"
    nr_log 'Bootstrap complete. NO GRUB installed. Verify and run target finalize with explicit disk.'
}

finalize() {
    validate_target
    case $DISTRO in debian13|ubuntu2404|almalinux9|rocky9) ;; *) nr_die 'Unsupported distro for finalize';; esac
    if [[ $DISTRO == almalinux9 || $DISTRO == rocky9 ]]; then nr_rpm_finalize; return; fi
    [[ -f $ROOT_DIR/root/nokvm-target ]] && [[ $(cat "$ROOT_DIR/root/nokvm-target") == "$DISTRO" ]] || nr_die 'Missing bootstrap target marker'
    [[ $DISK == /dev/* && -b $DISK ]] || nr_die 'Use --disk /dev/<whole-disk> (block device)'
    local rootdev pk actual
    rootdev=$(findmnt -rn -M "$ROOT_DIR" -o SOURCE)
    pk=$(lsblk -no PKNAME "$rootdev" | head -n1)
    actual=${rootdev#/dev/}
    [[ -n $pk && /dev/$pk == "$DISK" ]] || nr_die "Target root $rootdev does not belong directly to $DISK"
    if (( EFI == 1 )); then
        mountpoint -q "$ROOT_DIR/boot/efi" || nr_die 'EFI requested, but target ESP is not mounted at /boot/efi'
    fi
    if (( EFI == 1 )); then
        [[ -d /sys/firmware/efi ]] || nr_die 'Cannot install EFI bootloader when rescue was booted in BIOS mode'
        local espdev espuuid
        espdev=$(findmnt -rn -M "$ROOT_DIR/boot/efi" -o SOURCE)
        espuuid=$(blkid -s UUID -o value "$espdev")
        [[ -n $espuuid ]] || nr_die 'Missing ESP UUID'
        printf 'UUID=%s /boot/efi vfat umask=0077 0 1\n' "$espuuid" >> "$ROOT_DIR/etc/fstab"
    fi
    nr_confirm_isolate
    nr_confirm "INSTALL-GRUB $DISK" || nr_die 'Confirmation declined'
    trap 'cleanup_target_mounts "$ROOT_DIR"' EXIT
    prepare_target_mounts "$ROOT_DIR"
    if (( EFI == 1 )); then
        target_apt install -y grub-efi-amd64 efibootmgr
        chroot "$ROOT_DIR" grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=nokvm
        # Removable path boots when firmware NVRAM has no entry for this disk.
        chroot "$ROOT_DIR" grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable
    else
        target_apt install -y grub-pc
        chroot "$ROOT_DIR" grub-install --target=i386-pc "$DISK"
    fi
    chroot "$ROOT_DIR" update-initramfs -u -k all
    chroot "$ROOT_DIR" update-grub
    trap - EXIT
    cleanup_target_mounts "$ROOT_DIR"
    nr_log 'GRUB installed. Final reboot is still a manual decision.'
}

verify() {
    validate_target
    printf 'OS: '; grep '^PRETTY_NAME=' "$ROOT_DIR/etc/os-release" || :
    printf 'Root partition: '; findmnt -rn -M "$ROOT_DIR" -o SOURCE
    printf 'Kernel files:\n'; ls -l "$ROOT_DIR"/boot/vmlinuz* 2>/dev/null || :
    printf 'Initramfs files:\n'
    ls -l "$ROOT_DIR"/boot/initrd.img* 2>/dev/null || :
    ls -l "$ROOT_DIR"/boot/initramfs-*.img 2>/dev/null || :
    printf 'Network:\n'; cat "$ROOT_DIR/etc/network/interfaces" 2>/dev/null || :
    printf 'Authorized keys: '; [[ -s $ROOT_DIR/root/.ssh/authorized_keys ]] && echo present || echo MISSING
    printf 'GRUB config: '; [[ -s $ROOT_DIR/boot/grub/grub.cfg || -s $ROOT_DIR/boot/grub2/grub.cfg ]] && echo present || echo MISSING
}

case "$cmd" in
    list) printf '%s\n' debian13 ubuntu2404 almalinux9 rocky9;;
    plan)
        release_for "$DISTRO" >/dev/null
        case "$DISTRO" in
            debian13|ubuntu2404)
                printf '%s\n' "Target: $DISTRO" 'Backend: debootstrap onto a manually mounted ext4 partition' \
                    'Steps: bootstrap -> verify -> finalize GRUB -> verify -> manual reboot' \
                    'Network: DHCP or simple static IPv4; key-only SSH' \
                    'NOT covered: disk partitioning, ESP creation, RAID/LVM, Secure Boot, full system acceptance tests';;
            *) printf '%s\n' "Target: $DISTRO" 'Backend: DNF installroot in a pre-staged, SHA256-verified matching RPM runtime' \
                    'Requires trusted distro-matched OCI-exported runtime in rescue initramfs' \
                    'Steps: bootstrap -> verify -> finalize GRUB -> verify -> manual reboot' \
                    'NOT boot-tested on hardware; operator verifies GPG trust and EFI/BIOS compatibility';;
        esac;;
    bootstrap) bootstrap;;
    finalize) finalize;;
    verify) verify;;
    help|-h|--help) usage;;
    *) usage; exit 2;;
esac
