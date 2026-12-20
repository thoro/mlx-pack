#!/usr/bin/env bash
# Usage: sudo ./nvmet-cleanup.sh [expected-subsystem-nqn]
set -euo pipefail
# shellcheck source=nvmet-common.sh
source "$(dirname -- "$0")/nvmet-common.sh"

(( $# <= 1 )) || die "usage: $0 [expected-subsystem-nqn]"
lock_state
if [[ ! -d $state ]]; then
    printf 'No mlxpack target to clean up.\n'
    exit 0
fi
mapfile -t config < "$state/config"
(( ${#config[@]} == 6 )) || die "incomplete state in $state"
directory=${config[0]}
subnqn=${config[2]}
hostnqn=${config[3]}
port=${config[5]}
[[ $# == 0 || $1 == "$subnqn" ]] || die "active test has a different subsystem NQN"
paths
cleanup
