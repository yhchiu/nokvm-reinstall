#!/usr/bin/env bash
# RPM distro adapter helpers, sourced by targets/installer.sh.
# Uses a separately staged DNF runtime. Never partitions or reformats disks.
# Only EL9 x86_64; EFI/BIOS boot completion remains explicitly gated.

nr_rpm_runtime() {
    local id expected=$1 runtime=/opt/nokvm/rpm-runtime
    [[ -d $runtime && ! -L $runtime ]] || nr_die 'No RPM runtime staged in RAM rescue. See tools/build-rpm-runtime.sh'
    [[ -x $runtime/usr/bin/dnf ]] || nr_die 'Runtime lacks /usr/bin/dnf'
    [[ -f $runtime/etc/os-release ]] || nr_die 'RPM runtime missing /etc/os-release'
    id=$(sed -n 's/^ID=//p' "$runtime/etc/os-release" | head -n1 | tr -d '"')
    case "$expected:$id" in
        almalinux9:almalinux|rocky9:rocky) ;;
        *) nr_die "Runtime distro $id does not match target $expected";;
    esac
    [[ $(uname -m) == x86_64 ]] || nr_die 'RPM adapter supports x86_64 only'
    printf '%s\n' "$runtime"
}

nr_rpm_repos_verified() {
    local runtime=$1 files f
    shopt -s nullglob
    files=("$runtime/etc/yum.repos.d/"*.repo)
    shopt -u nullglob
    ((${#files[@]})) || nr_die 'RPM runtime has no repository files'
    # Fail closed for disabled PACKAGE signature checks. Some official EL9
    # repositories legitimately have unsigned metadata (repo_gpgcheck=0).
    # DNF enforces package GPG checks; pin provenance of the runtime upstream.
    for f in "${files[@]}"; do
        if grep -Eiq '^[[:space:]]*gpgcheck[[:space:]]*=[[:space:]]*(0|false)[[:space:]]*$' "$f"; then
            nr_die "Unsigned repository policy detected: $f"
        fi
    done
}

nr_rpm_bootstrap() {
    local runtime source uuid repo_mount= target_mount=
    runtime=$(nr_rpm_runtime "$DISTRO")
    nr_rpm_repos_verified "$runtime"
    nr_require mount; nr_require umount; nr_require chroot; nr_require openssl
    nr_require ssh-keygen; nr_require blkid
    [[ ! -e $ROOT_DIR/etc/os-release ]] || nr_die 'Target already contains an OS'
    source=$(findmnt -rn -M "$ROOT_DIR" -o SOURCE)
    nr_confirm "BOOTSTRAP $DISTRO $source" || nr_die 'Confirmation declined'
    nr_log 'Starting RPM installroot with cryptographic package signature verification'
    # Runtime must be fully resident in RAM, away from target disk.
    mkdir -p "$runtime/mnt/nokvm-target" "$runtime"/{proc,sys,dev,run}
    rm -f -- "$runtime/etc/resolv.conf"
    cp -L /etc/resolv.conf "$runtime/etc/resolv.conf"
    trap 'nr_rpm_cleanup "$runtime"' EXIT
    mount --bind "$ROOT_DIR" "$runtime/mnt/nokvm-target"
    mount --bind /dev "$runtime/dev"
    mount -t proc proc "$runtime/proc"
    mount --bind /sys "$runtime/sys"
    # Cleanup trap is installed before first mount to handle partial setup.
    # DNF may resolve file:// GPG key references relative to installroot.
    # Stage repo definitions and key files from the digest-pinned runtime.
    mkdir -p "$ROOT_DIR/etc/pki/rpm-gpg" "$ROOT_DIR/etc/yum.repos.d"
    cp -a "$runtime/etc/yum.repos.d/." "$ROOT_DIR/etc/yum.repos.d/"
    if [[ -d $runtime/etc/pki/rpm-gpg ]]; then
        cp -a "$runtime/etc/pki/rpm-gpg/." "$ROOT_DIR/etc/pki/rpm-gpg/"
    fi
    # Never disable package signature verification. The matching distro's
    # release package will establish the repo + key configuration permanently.
    # SELinux installroot support depends on target scripts and RPM labels;
    # relabel on the first boot is required by the resulting OS.
    chroot "$runtime" /usr/bin/dnf -y --releasever=9 \
        --installroot=/mnt/nokvm-target \
        --setopt=reposdir=/etc/yum.repos.d \
        --setopt=gpgcheck=1 --setopt=localpkg_gpgcheck=1 \
        --setopt=install_weak_deps=False \
        install "${DISTRO%9}-release" systemd passwd shadow-utils bash coreutils \
        kernel kernel-core kernel-modules dracut openssh-server \
        NetworkManager grub2-tools grub2-common sudo ca-certificates \
        selinux-policy-targeted policycoreutils
    # target contains its own release package + repos now; refuse a partial state.
    [[ -e $ROOT_DIR/etc/os-release && -x $ROOT_DIR/usr/sbin/sshd ]] || nr_die 'RPM bootstrap incomplete'
    mkdir -p "$ROOT_DIR/etc/NetworkManager/system-connections" "$ROOT_DIR/root/.ssh" "$ROOT_DIR/etc/ssh/sshd_config.d"
    chmod 700 "$ROOT_DIR/root/.ssh" "$ROOT_DIR/etc/NetworkManager/system-connections"
    local uuid_string
    uuid_string=$(cat /proc/sys/kernel/random/uuid)
    {
        printf '[connection]\nid=nokvm-uplink\nuuid=%s\ntype=ethernet\ninterface-name=%s\nautoconnect=true\n\n' "$uuid_string" "$IFACE"
        printf '[ipv4]\nmethod=%s\n' "$([[ $MODE == dhcp ]] && echo auto || echo manual)"
        if [[ $MODE == static ]]; then
            printf 'address1=%s,%s\ndns=%s;\n' "$ADDRESS" "$GATEWAY" "$DNS"
        fi
        printf '\n[ipv6]\nmethod=disabled\n'
    } > "$ROOT_DIR/etc/NetworkManager/system-connections/nokvm-uplink.nmconnection"
    chmod 600 "$ROOT_DIR/etc/NetworkManager/system-connections/nokvm-uplink.nmconnection"
    nr_target_link "$ROOT_DIR" "$IFACE" "$MAC"
    printf '%s\n' "$HOSTNAME" > "$ROOT_DIR/etc/hostname"
    printf '127.0.0.1 localhost\n127.0.1.1 %s\n' "$HOSTNAME" > "$ROOT_DIR/etc/hosts"
    uuid=$(blkid -s UUID -o value "$source")
    [[ -n $uuid ]] || nr_die 'Missing root filesystem UUID'
    printf 'UUID=%s / ext4 defaults 0 1\n' "$uuid" > "$ROOT_DIR/etc/fstab"
    local secret
    secret=$(openssl rand -hex 32)
    printf 'root:%s\n' "$secret" | chroot "$ROOT_DIR" /usr/sbin/chpasswd
    unset secret
    install -m 600 "$SSH_KEY" "$ROOT_DIR/root/.ssh/authorized_keys"
    cat > "$ROOT_DIR/etc/ssh/sshd_config.d/99-nokvm.conf" <<'CFG'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
CFG
    mkdir -p "$ROOT_DIR/run/sshd"
    chroot "$ROOT_DIR" /usr/sbin/sshd -t
    touch "$ROOT_DIR/.autorelabel"
    printf '%s\n' "$DISTRO" > "$ROOT_DIR/root/nokvm-target"
    nr_rpm_cleanup "$runtime"
    trap - EXIT
    nr_log 'RPM bootstrap complete. Filesystem NOT repartitioned; run finalize separately.'
}

nr_rpm_cleanup() {
    local runtime=$1 path
    for path in sys proc dev mnt/nokvm-target; do
        if mountpoint -q "$runtime/$path"; then
            umount "$runtime/$path" || nr_warn "Failed to unmount $runtime/$path"
        fi
    done
}

nr_rpm_finalize() {
    local source pk espdev espuuid osname efi_dir efi_esp_part
    nr_require chroot; nr_require lsblk; nr_require blkid; nr_require mountpoint
    source=$(findmnt -rn -M "$ROOT_DIR" -o SOURCE)
    pk=$(lsblk -no PKNAME "$source" | head -n1)
    [[ -n $pk && $DISK == "/dev/$pk" && -b $DISK ]] || nr_die 'Explicit --disk must be parent whole disk of target root'
    [[ -f $ROOT_DIR/root/nokvm-target && $(cat "$ROOT_DIR/root/nokvm-target") == "$DISTRO" ]] || nr_die 'Incorrect RPM bootstrap marker'
    case "$DISTRO" in almalinux9) osname=almalinux;; rocky9) osname=rocky;; esac
    if ((EFI)); then
        [[ -d /sys/firmware/efi ]] || nr_die 'Rescue is not booted in UEFI mode'
        mountpoint -q "$ROOT_DIR/boot/efi" || nr_die 'EFI system partition must be pre-mounted at target /boot/efi'
        espdev=$(findmnt -rn -M "$ROOT_DIR/boot/efi" -o SOURCE)
        [[ $(findmnt -rn -M "$ROOT_DIR/boot/efi" -o FSTYPE) == vfat ]] || nr_die 'ESP must be FAT'
        espuuid=$(blkid -s UUID -o value "$espdev")
        [[ -n $espuuid ]] || nr_die 'Missing ESP UUID'
        efi_esp_part=$(lsblk -no PARTN "$espdev" | head -n1)
        [[ $efi_esp_part =~ ^[0-9]+$ ]] || nr_die 'ESP must be a disk partition'
    fi
    nr_confirm "INSTALL-GRUB $DISK" || nr_die 'Confirmation declined'
    trap 'cleanup_target_mounts "$ROOT_DIR"' EXIT
    prepare_target_mounts "$ROOT_DIR"
    if ((EFI)); then
        chroot "$ROOT_DIR" /usr/bin/dnf -y install grub2-efi-x64 shim-x64 efibootmgr
        printf 'UUID=%s /boot/efi vfat umask=0077 0 1\n' "$espuuid" >> "$ROOT_DIR/etc/fstab"
        # This follows the EL9 packaged signed shim/GRUB approach. Do not
        # invoke grub2-install for UEFI signed bootloader binaries.
        efi_dir="$ROOT_DIR/boot/efi/EFI/$osname"
        [[ -s $efi_dir/shimx64.efi ]] || nr_die "Missing signed shim: $efi_dir/shimx64.efi"
        chroot "$ROOT_DIR" /usr/sbin/efibootmgr -c -d "$DISK" -p "$efi_esp_part" \
            -L 'nokvm-reinstall' -l "\\\\EFI\\\\$osname\\\\shimx64.efi"
    else
        chroot "$ROOT_DIR" /usr/bin/dnf -y install grub2-pc grub2-pc-modules
        chroot "$ROOT_DIR" grub2-install --target=i386-pc "$DISK"
    fi
    chroot "$ROOT_DIR" dracut --force --regenerate-all
    chroot "$ROOT_DIR" grub2-mkconfig -o /boot/grub2/grub.cfg
    chroot "$ROOT_DIR" systemctl enable sshd.service NetworkManager.service
    cleanup_target_mounts "$ROOT_DIR"
    trap - EXIT
    nr_log 'RPM GRUB/Dracut configured. Reboot requires operator validation.'
}
