# Sourced by test.sh in its private directory, under its cleanup trap.
target_reply() {
    printf %s "$1" >&"${SERVER[1]}"
    read -r -t 10 reply <&"${SERVER[0]}"
}
target_command() {
    target_reply "$1"
    [[ $reply == ok ]]
}
reader_reply() {
    read -r -t 10 response <&4
    [[ $response == "${1:-ok}" ]]
}
read_command() {
    printf %s "$1" >&3
    reader_reply
    if [[ $OSTYPE == darwin* ]]; then
        local call err=0
        case $1 in
            t) call=read/timeout; err=5 ;;
            f) call=pread/child; err=5 ;;
            r) call=pread/both-packs ;;
            i) call=pread/start ;;
            S|M) call=pread/stream-start ;;
            E) call=pread/stream-verified ;;
            *) call=$1 ;;
        esac
        echo "ok call=$call errno=$err file=tree/lib/model/weights"
    fi
}
start_reader() {
    export MLX_PACK_LOG="$tmp/$1.log"
    if [[ $OSTYPE == darwin* ]]; then
        # Set insertion directly on our binary. Protected launchers strip DYLD_*.
        MLX_PACK_CONFIG="$tmp/$2" DYLD_INSERT_LIBRARIES="$shim" "$bin/reconnect" "${@:3}" <request >response &
    else
        MLX_PACK_CONFIG="$tmp/$2" LD_PRELOAD="$shim" "$bin/reconnect" "${@:3}" <request >response &
    fi
    client=$!
    exec 3>request 4<response
    reader_reply
}
stop_reader() {
    printf q >&3
    wait "$client"
    unset client
    exec 3>&- 4<&-
}
wait_for_event() {
    for _ in {1..400}; do
        if [[ $(grep -c "$1" "$MLX_PACK_LOG" 2>/dev/null || true) -ge ${2:-1} ]]; then return; fi
        sleep 0.1
    done
    cat "$MLX_PACK_LOG" >&2
    exit 1
}
alternate_writer() {
    MLX_PACK_CONFIG="$tmp/writer" "$bin/library" "$@"
}

mkfifo request response
target_reply p
alternate=$reply
sed '1s/^{/{"io_timeout_s":2,/' config > timed
sed "s/\"trsvcid\":$port/\"trsvcid\":$alternate/" config > writer
sed "s/\"trsvcid\":$port/\"trsvcid\":$port},{\"traddr\":\"127.0.0.1\",\"trsvcid\":$alternate/" timed > multipath
