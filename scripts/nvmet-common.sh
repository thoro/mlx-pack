#!/usr/bin/env bash
# Sourced by the two sudo entry points. Never source state as shell code.
set -euo pipefail
umask 077
root=/sys/kernel/config/nvmet
modules=/sys/module
base=/run/mlxpack-nvmet
state=$base/active

die() {
    printf 'nvmet: %s\n' "$*" >&2
    exit 1
}

lock_state() {
    (( EUID == 0 )) || die "run with sudo"
    mkdir -p "$base"
    [[ ! -L $base && $(stat -c %u:%a "$base") == 0:700 ]] || die "unsafe state directory $base"
    exec 9<"$base"
    flock -x 9
}

paths() {
    : "${subnqn:?}" "${hostnqn:?}" "${port:?}" "${directory:?}"
    sub=$root/subsystems/$subnqn
    host=$root/hosts/$hostnqn
    ns=$sub/namespaces/1
    allowed=$sub/allowed_hosts/$hostnqn
    listener=$root/ports/$port
    link=$listener/subsystems/$subnqn
}

# Record only objects successfully created by this invocation. Include the
# inode so a replacement at a familiar path is never mistaken for our object.
remember() {
    stat -c '%d:%i' -- "$2" > "$state/$1"
}

check_identity() {
    [[ -f $state/$1 && $(stat -c '%d:%i' -- "$2") == "$(<"$state/$1")" ]] ||
        die "refusing to touch an unrecognized object at $2"
}

remove_owned() {
    local key=$1 path=$2
    [[ -f $state/$key ]] || return 0
    if [[ -e $path || -L $path ]]; then
        check_identity "$key" "$path"
        printf 'Removing %s\n' "$path"
        case $key in
            link|allowed|image) unlink -- "$path" ;;
            namespace)
                if [[ $(<"$path/enable") == 1 ]]; then
                    printf '0\n' > "$path/enable"
                fi
                rmdir -- "$path" ;;
            nvmet_tcp|nvmet)
                # The last controller may still be releasing its references.
                if ! rmmod "$key" 2>/dev/null; then
                    sleep 1
                    check_identity "$key" "$path"
                    rmmod "$key"
                fi ;;
            *) rmdir -- "$path" ;;
        esac
    fi
    rm -- "$state/$key"
}

cleanup() {
    # Persist unfinished work on error so the next invocation can resume.
    rm -f -- "$state/ready"
    remove_owned link "$link"
    remove_owned listener "$listener"
    remove_owned namespace "$ns"
    remove_owned allowed "$allowed"
    remove_owned subsystem "$sub"
    remove_owned host "$host"
    if [[ -f $state/backing ]]; then
        remove_owned image "$(<"$state/backing")"
    fi
    remove_owned directory "$directory"
    remove_owned nvmet_tcp "$modules/nvmet_tcp"
    remove_owned nvmet "$modules/nvmet"
    rm -f -- "$state/backing" "$state/config"
    rmdir "$state"
    printf 'Cleaned up %s\n' "$subnqn"
}
