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
    uuid=$(blkid -s UUID -o value "$source")
    [[ -n $uuid ]] || nr_die 'Missing root filesystem UUID'
    nr_confirm_isolate
    nr_confirm "BOOTSTRAP $DISTRO $source" || nr_die 'Confirmation declined'
    nr_log 'Starting RPM installroot with cryptographic package signature verification'
    # Runtime must be fully resident in RAM, away from target disk.
    mkdir -p "$runtime/mnt/nokvm-target" "$runtime"/{proc,sys,dev,run}
    rm -f -- "$runtime/etc/resolv.conf"
    cp -L /etc/resolv.conf "$runtime/etc/resolv.conf"
    # Expand the path now. The EXIT trap runs after this function's locals
    # are gone, and set -u would otherwise hide the original failure.
    trap "nr_rpm_cleanup $(printf '%q' "$runtime")" EXIT
    mount --bind /dev "$runtime/dev"
    mount -t proc proc "$runtime/proc"
    mount --bind /sys "$runtime/sys"
    # /dev/fd is required by dracut's bash. Mount the target's virtual
    # filesystems first, then rbind so dnf scriptlets see the same tree as
    # later chroot "$ROOT_DIR" commands. A plain bind would hide them.
    ln -sfn /proc/self/fd /dev/fd
    mkdir -p "$ROOT_DIR"/{proc,sys,dev,run}
    mount --bind /dev "$ROOT_DIR/dev"
    mount -t proc proc "$ROOT_DIR/proc"
    mount --bind /sys "$ROOT_DIR/sys"
    mount -t tmpfs -o mode=0755 tmpfs "$ROOT_DIR/run"
    mount --rbind "$ROOT_DIR" "$runtime/mnt/nokvm-target"
    # The kernel scriptlet reads /etc/kernel/cmdline when it exists. Without
    # this file it copies the rescue command line (rdinit=/init, no root UUID).
    # hostonly=no stops dracut from baking in the rescue kernel and its RAM root.
    mkdir -p "$ROOT_DIR/etc/kernel" "$ROOT_DIR/etc/dracut.conf.d"
    printf 'console=ttyS0,115200n8 root=UUID=%s ro\n' "$uuid" > "$ROOT_DIR/etc/kernel/cmdline"
    printf 'hostonly=no\n' > "$ROOT_DIR/etc/dracut.conf.d/nokvm.conf"
    # DNF may resolve file:// GPG key references relative to installroot.
    # Stage repo definitions and key files from the digest-pinned runtime.
    mkdir -p "$ROOT_DIR/etc/pki/rpm-gpg" "$ROOT_DIR/etc/yum.repos.d"
    cp -a "$runtime/etc/yum.repos.d/." "$ROOT_DIR/etc/yum.repos.d/"
    if [[ -d $runtime/etc/pki/rpm-gpg ]]; then
        cp -a "$runtime/etc/pki/rpm-gpg/." "$ROOT_DIR/etc/pki/rpm-gpg/"
    fi
    # --installroot reads $rltype and $contentdir from the target, not the
    # runtime. Rocky leaves $rltype empty for the normal BaseOS repo.
    if [[ -d $runtime/etc/dnf/vars ]]; then
        mkdir -p "$ROOT_DIR/etc/dnf/vars"
        cp -a "$runtime/etc/dnf/vars/." "$ROOT_DIR/etc/dnf/vars/"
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
        NetworkManager grub2-tools grub2-common sudo ca-certificates dnf iproute \
        selinux-policy-targeted policycoreutils
    # target contains its own release package + repos now; refuse a partial state.
    [[ -e $ROOT_DIR/etc/os-release && -x $ROOT_DIR/usr/sbin/sshd ]] || nr_die 'RPM bootstrap incomplete'
    # The filesystem package points resolv.conf at a runtime path that does
    # not exist in the install root. Later package installs need a real file.
    rm -f -- "$ROOT_DIR/etc/resolv.conf"
    install -m 644 /etc/resolv.conf "$ROOT_DIR/etc/resolv.conf"
    mkdir -p "$ROOT_DIR/etc/NetworkManager/system-connections" "$ROOT_DIR/root/.ssh" "$ROOT_DIR/etc/ssh/sshd_config.d"
    chmod 700 "$ROOT_DIR/root/.ssh" "$ROOT_DIR/etc/NetworkManager/system-connections"
    local uuid_string
    uuid_string=$(cat /proc/sys/kernel/random/uuid)
    {
        printf '[connection]\nid=nokvm-uplink\nuuid=%s\ntype=ethernet\nautoconnect=true\n\n' "$uuid_string"
        printf '[ethernet]\nmac-address=%s\n\n' "$MAC"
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
    # EL9 installroot does not create host keys, so sshd -t exits first.
    chroot "$ROOT_DIR" /usr/bin/ssh-keygen -A
    chroot "$ROOT_DIR" /usr/sbin/sshd -t
    touch "$ROOT_DIR/.autorelabel"
    printf '%s\n' "$DISTRO" > "$ROOT_DIR/root/nokvm-target"
    nr_rpm_cleanup "$runtime"
    trap - EXIT
    nr_log 'RPM bootstrap complete. Filesystem NOT repartitioned; run finalize separately.'
}

nr_rpm_cleanup() {
    local runtime=$1 path
    for path in \
        mnt/nokvm-target/run mnt/nokvm-target/sys mnt/nokvm-target/proc mnt/nokvm-target/dev \
        sys proc dev mnt/nokvm-target; do
        if mountpoint -q "$runtime/$path"; then
            umount "$runtime/$path" || nr_warn "Failed to unmount $runtime/$path"
        fi
    done
    # rbind copied these, so the source mounts are still busy until dropped.
    if [[ -n ${ROOT_DIR:-} ]]; then
        for path in run sys proc dev; do
            if mountpoint -q "$ROOT_DIR/$path"; then
                umount "$ROOT_DIR/$path" || nr_warn "Failed to unmount $ROOT_DIR/$path"
            fi
        done
    fi
}

nr_rpm_finalize() {
    local source pk espdev espuuid osname efi_dir efi_esp_part opts entry tmp entries bls_linux bls_base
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
    nr_confirm_isolate
    nr_confirm "INSTALL-GRUB $DISK" || nr_die 'Confirmation declined'
    ln -sfn /proc/self/fd /dev/fd
    trap 'cleanup_target_mounts "$ROOT_DIR"' EXIT
    prepare_target_mounts "$ROOT_DIR"
    rm -f -- "$ROOT_DIR/etc/resolv.conf"
    install -m 644 /etc/resolv.conf "$ROOT_DIR/etc/resolv.conf"
    if ((EFI)); then
        chroot "$ROOT_DIR" /usr/bin/dnf -y install grub2-efi-x64 shim-x64 efibootmgr
        # nofail: a missing ESP module in the initramfs must not drop to emergency.
        printf 'UUID=%s /boot/efi vfat umask=0077,nofail,x-systemd.device-timeout=10 0 2\n' "$espuuid" >> "$ROOT_DIR/etc/fstab"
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
    if [[ ! -f $ROOT_DIR/etc/default/grub ]]; then
        mkdir -p "$ROOT_DIR/etc/default"
        printf 'GRUB_TIMEOUT=5\nGRUB_ENABLE_BLSCFG=true\n' > "$ROOT_DIR/etc/default/grub"
    fi
    if [[ -f $ROOT_DIR/etc/default/grub ]] && ! grep -q 'console=ttyS0' "$ROOT_DIR/etc/default/grub"; then
        if grep -q '^GRUB_CMDLINE_LINUX=' "$ROOT_DIR/etc/default/grub"; then
            sed -i 's/^GRUB_CMDLINE_LINUX="\(.*\)"/GRUB_CMDLINE_LINUX="\1 console=ttyS0,115200n8"/' "$ROOT_DIR/etc/default/grub"
        else
            printf 'GRUB_CMDLINE_LINUX="console=ttyS0,115200n8"\n' >> "$ROOT_DIR/etc/default/grub"
        fi
    fi
    if [[ -f $ROOT_DIR/etc/default/grub ]] && ! grep -q '^GRUB_TERMINAL=' "$ROOT_DIR/etc/default/grub"; then
        printf 'GRUB_TERMINAL="serial console"\nGRUB_SERIAL_COMMAND="serial --unit=0 --speed=115200"\n' >> "$ROOT_DIR/etc/default/grub"
    fi
    if [[ -f $ROOT_DIR/etc/default/grub ]] && ! grep -q '^GRUB_DISABLE_OS_PROBER=' "$ROOT_DIR/etc/default/grub"; then
        printf 'GRUB_DISABLE_OS_PROBER=true\n' >> "$ROOT_DIR/etc/default/grub"
    fi
    if ! mountpoint -q "$ROOT_DIR/run"; then
        mount -t tmpfs -o mode=0755 tmpfs "$ROOT_DIR/run"
    fi
    chroot "$ROOT_DIR" dracut --no-hostonly --force --regenerate-all
    compgen -G "$ROOT_DIR/boot/initramfs-*.img" >/dev/null || nr_die 'dracut did not write an initramfs'
    if mountpoint -q "$ROOT_DIR/run"; then umount "$ROOT_DIR/run"; fi
    chroot "$ROOT_DIR" grub2-mkconfig -o /boot/grub2/grub.cfg
    # grubby writes "root=/dev/vda1 ro" and drops /etc/kernel/cmdline.
    # Put the UUID and serial console back into every BLS entry.
    opts=$(tr -s '[:space:]' ' ' < "$ROOT_DIR/etc/kernel/cmdline")
    opts=${opts% }
    [[ $opts == *console=ttyS0* && $opts == *root=UUID=* ]] || nr_die 'Kernel cmdline is incomplete'
    shopt -s nullglob
    entries=("$ROOT_DIR/boot/loader/entries/"*.conf)
    shopt -u nullglob
    ((${#entries[@]})) || nr_die 'No BLS boot entry'
    for entry in "${entries[@]}"; do
        tmp=$(mktemp)
        awk -v opts="$opts" '
            BEGIN { done = 0 }
            /^options[[:space:]]/ { print "options " opts; done = 1; next }
            { print }
            END { if (!done) print "options " opts }
        ' "$entry" > "$tmp"
        cat "$tmp" > "$entry"
        rm -f "$tmp"
        # grub2-mkrelpath sometimes stores /vmlinuz while the file is /boot/vmlinuz.
        bls_linux=$(awk '$1=="linux"{print $2; exit}' "$entry")
        bls_base=${bls_linux#/}
        if [[ -n $bls_linux && $bls_linux != /boot/* && -f $ROOT_DIR/boot/$bls_base ]]; then
            tmp=$(mktemp)
            awk '
                $1=="linux" || $1=="initrd" {
                    if ($2 !~ "^/boot/") $2="/boot" $2
                    print $1, $2
                    next
                }
                { print }
            ' "$entry" > "$tmp"
            cat "$tmp" > "$entry"
            rm -f "$tmp"
        fi
    done
    grep -q 'console=ttyS0' "$ROOT_DIR"/boot/loader/entries/*.conf || nr_die 'Boot entry has no serial console'
    grep -q '^linux /boot/' "$ROOT_DIR"/boot/loader/entries/*.conf || nr_die 'BLS kernel path is not under /boot'
    if ((EFI)); then
        # OVMF drops the NVRAM entry created while the rescue disk was attached.
        # The installed disk must also boot from the removable EFI path. The
        # signed shim looks for grub.cfg beside itself, then that file loads
        # the real config on the root filesystem.
        local rootuuid stub
        rootuuid=$(blkid -s UUID -o value "$source")
        [[ -n $rootuuid ]] || nr_die 'Missing root UUID for EFI GRUB'
        [[ -s $efi_dir/grubx64.efi ]] || nr_die "Missing signed GRUB: $efi_dir/grubx64.efi"
        stub="$efi_dir/grub.cfg"
        cat > "$stub" <<EOF
search --no-floppy --fs-uuid --set=root $rootuuid
set prefix=(\$root)/boot/grub2
export \$prefix
configfile \$prefix/grub.cfg
EOF
        mkdir -p "$ROOT_DIR/boot/efi/EFI/BOOT"
        cp -a "$efi_dir/shimx64.efi" "$ROOT_DIR/boot/efi/EFI/BOOT/BOOTX64.EFI"
        cp -a "$efi_dir/grubx64.efi" "$ROOT_DIR/boot/efi/EFI/BOOT/grubx64.efi"
        cp -a "$stub" "$ROOT_DIR/boot/efi/EFI/BOOT/grub.cfg"
    fi
    chroot "$ROOT_DIR" systemctl enable sshd.service NetworkManager.service
    cleanup_target_mounts "$ROOT_DIR"
    trap - EXIT
    nr_log 'RPM GRUB/Dracut configured. Reboot requires operator validation.'
}
