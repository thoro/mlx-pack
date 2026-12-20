#!/usr/bin/env bash
# Usage: sudo ./nvmet-setup.sh DIR SIZE SUBNQN HOSTNQN [IPV4 [PORT]]
#        ./nvmet-setup.sh --dry-run /var/tmp 4G nqn.test:disk nqn.test:host
set -euo pipefail
# shellcheck source=nvmet-common.sh
source "$(dirname -- "$0")/nvmet-common.sh"

dry=0
if [[ ${1:-} == --dry-run ]]; then dry=1; shift; fi
(( $# >= 4 && $# <= 6 )) || die "usage: $0 [--dry-run] DIR SIZE SUBNQN HOSTNQN [IPV4 [PORT]]"
[[ -n $1 && $1 != *$'\n'* ]] || die "invalid backing directory"
directory=$(realpath -m -- "$1")
[[ $directory != *$'\n'* ]] || die "invalid backing directory"
[[ $2 =~ ^[1-9][0-9]*([KMGT](iB)?)?$ ]] || die "size must be bytes or e.g. 4G or 4GiB"
size=$(numfmt --from=iec "${2%iB}") || die "invalid size $2"
subnqn=$3
hostnqn=$4
addr=${5:-127.0.0.1}
port=${6:-4420}
for name in "$subnqn" "$hostnqn"; do
    [[ $name =~ ^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,222}$ ]] || die "invalid NQN: $name"
done
[[ $subnqn != nqn.2014-08.org.nvmexpress.discovery ]] || die "reserved subsystem NQN"
[[ $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]] || die "invalid port number"
[[ $addr =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "expected IPv4 address"
IFS=. read -r -a octets <<< "$addr"
for octet in "${octets[@]}"; do
    [[ $octet =~ ^(0|[1-9][0-9]{0,2})$ && $octet -le 255 ]] || die "invalid IPv4 octet"
done
paths

config() {
    printf '%s\n' "$directory" "$size" "$subnqn" "$hostnqn" "$addr" "$port"
}

create() {
    local key=$1 path=$2
    shift 2
    printf '%q ' "$@"
    printf '%q\n' "$path"
    if (( ! dry )); then
        "$@" "$path"
        remember "$key" "$path"
    fi
}

attribute() {
    printf 'echo %q > %q\n' "$2" "$1"
    if (( ! dry )); then printf '%s\n' "$2" > "$1"; fi
}

load_module() {
    local name=$1
    if [[ -d $modules/$name ]]; then
        printf 'Using loaded module %s\n' "$name"
        return
    fi
    printf 'modprobe %s\n' "$name"
    if (( ! dry )); then
        modprobe --first-time "$name" ||
            die "cannot load $name. Check the kernel NVMe target modules for $(uname -r)"
        remember "$name" "$modules/$name"
    fi
}

check_existing() {
    if [[ ! -f $state/ready ]] || ! cmp -s "$state/config" <(config); then
        die "different or partial setup in $state. Check nvmet-cleanup.sh before retrying"
    fi
    local backing
    backing=$(<"$state/backing")
    check_identity image "$backing"
    check_identity subsystem "$sub"
    check_identity namespace "$ns"
    check_identity allowed "$allowed"
    check_identity listener "$listener"
    check_identity link "$link"
    [[ $(stat -c %s -- "$backing") == "$size" && $(<"$sub/attr_allow_any_host") == 0 &&
       $allowed -ef $host && $link -ef $sub && $(<"$ns/device_path") == "$backing" &&
       $(<"$ns/enable") == 1 && $(<"$listener/addr_trtype") == tcp &&
       $(<"$listener/addr_adrfam") == ipv4 && $(<"$listener/addr_traddr") == "$addr" &&
       $(<"$listener/addr_trsvcid") == "$port" ]] || die "existing target changed"
    printf 'Already configured %s on %s:%s using %s\n' "$subnqn" "$addr" "$port" "$backing"
}

rollback() {
    local status=$?
    trap - EXIT
    printf 'Setup failed. Rolling back owned resources.\n' >&2
    cleanup
    exit "$status"
}

if (( ! dry )); then
    lock_state
    if [[ -d $state ]]; then
        check_existing
        exit 0
    fi
    mkdir "$state"
    trap rollback EXIT
    config > "$state/config"
fi
load_module nvmet
load_module nvmet_tcp
if (( ! dry )); then
    [[ -d $root/subsystems && -d $root/ports && -d $root/hosts ]] ||
        die "missing $root. Check that configfs is mounted at /sys/kernel/config"
    [[ ! -e $sub && ! -e $listener ]] || die "subsystem or port ID already exists. Choose a free NQN and port"
fi

if [[ ! -d $directory ]]; then create directory "$directory" mkdir --; fi
if (( dry )); then
    backing=$directory/mlxpack-XXXXXXXX.img
    printf 'mktemp %q\n' "$backing"
else
    backing=$(mktemp -- "$directory/mlxpack-XXXXXXXX.img")
    printf '%s\n' "$backing" > "$state/backing"
    remember image "$backing"
fi
printf 'truncate -s %s %q\n' "$size" "$backing"
if (( ! dry )); then truncate -s "$size" -- "$backing"; fi

create subsystem "$sub" mkdir --
attribute "$sub/attr_allow_any_host" 0
if [[ ! -d $host ]]; then create host "$host" mkdir --; fi
create allowed "$allowed" ln -sT -- "$host"
create namespace "$ns" mkdir --
attribute "$ns/device_path" "$backing"
attribute "$ns/enable" 1
create listener "$listener" mkdir --
attribute "$listener/addr_trtype" tcp
attribute "$listener/addr_adrfam" ipv4
attribute "$listener/addr_traddr" "$addr"
attribute "$listener/addr_trsvcid" "$port"
create link "$link" ln -sT -- "$sub"
if (( ! dry )); then
    touch "$state/ready"
    trap - EXIT
    printf 'Configured %s namespace 1 on %s:%s for %s using %s\n' "$subnqn" "$addr" "$port" "$hostnqn" "$backing"
fi
