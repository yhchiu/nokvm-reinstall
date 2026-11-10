#!/usr/bin/env bash
# Pure filesystem transaction helper, also exercised with temporary test files.
nr_bridge_restore_files() {
    local state=$1 conf=$2 tmp
    [[ -d $state && ! -L $state && -f $state/interfaces.before && ! -L $state/interfaces.before ]] || return 1
    [[ -f $conf && ! -L $conf ]] || return 1
    tmp=$(mktemp "${conf}.nokvm-restore.XXXXXXXX") || return 1
    if ! install -m 644 "$state/interfaces.before" "$tmp"; then rm -f "$tmp"; return 1; fi
    mv -f -- "$tmp" "$conf"
}
