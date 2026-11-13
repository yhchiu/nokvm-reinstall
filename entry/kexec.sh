#!/usr/bin/env bash
# Opt-in replacement-kernel entry using kexec. No GRUB fallback; use with extreme care.
set -Eeuo pipefail
umask 077
BASE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../lib/common.sh
source "$BASE/lib/common.sh"
# shellcheck source=../lib/boot.sh
source "$BASE/lib/boot.sh"

BOOT=/boot/nokvm-rescue
STATE=/root/nokvm-rescue
KERNEL=$BOOT/vmlinuz-lts
INITRD=$BOOT/initramfs-rescue.gz

action=${1:-help}; shift || :
experimental=0
while (($#)); do
    case "$1" in
      --experimental-execute) experimental=1; shift;;
      -h|--help) action=help; shift;;
      *) nr_die "Unknown kexec option: $1";;
    esac
 done

usage() {
    cat <<'HELP'
Entry: kexec (EXPERIMENTAL)
  nokvm-reinstall entry kexec check
  nokvm-reinstall entry kexec load
  nokvm-reinstall entry kexec unload
  nokvm-reinstall entry kexec execute --experimental-execute

Unlike GRUB one-shot, kexec does not change the bootloader. A reset or power
cycle returns to the existing bootloader. It skips firmware initialization.
`load` never switches the kernel; `execute` requires a typed risk declaration.
No partition changes or automatic target installs are performed.
HELP
}
check() {
    nr_root
    nr_require kexec; nr_require sha256sum
    [[ $(uname -m) == x86_64 ]] || nr_die 'Only x86_64 supported'
    [[ -f $STATE/state && -s $KERNEL && -s $INITRD ]] || nr_die 'Rescue not prepared'
    [[ $(nr_boot_secureboot) != enabled ]] || nr_die 'Secure Boot / lockdown may prohibit kexec'
    (cd "$BOOT" && sha256sum -c "$STATE/boot.sha256") || nr_die 'Kernel/initrd integrity check failed'
    printf 'Kernel: %s\nInitrd: %s\nCommand line: rdinit=/init kexec_load_disabled=0\n' "$KERNEL" "$INITRD"
    nr_warn 'kexec is not an automatic one-shot GRUB rollback. A reboot returns to the existing bootloader.'
}
case "$action" in
    check) check;;
    load)
        check
        kexec -l "$KERNEL" --initrd="$INITRD" --command-line='rdinit=/init kexec_load_disabled=0'
        nr_log 'Rescue kernel loaded, NOT executed. Use unload to cancel.';;
    unload)
        nr_root; nr_require kexec
        kexec -u
        nr_log 'Unloaded staged kexec kernel.';;
    execute)
        (( experimental == 1 )) || nr_die 'Must provide --experimental-execute'
        check
        nr_confirm_isolate
        nr_confirm 'I ACCEPT KEXEC NETWORK LOSS' || nr_die 'Confirmation declined'
        nr_warn 'Last chance: kernel switch drops all SSH sessions. Recovery is a reboot to the existing bootloader.'
        nr_confirm 'EXECUTE KEXEC NOW' || nr_die 'Confirmation declined'
        sync
        exec kexec -e;;
    help|-h|--help) usage;;
    *) usage; exit 2;;
esac
