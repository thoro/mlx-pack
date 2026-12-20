# Sourced after driver.sh with an idle target. Count bytes on the target
# across every connection, including block rounding and control traffic.
window() {
    local label=$1 bytes ns
    shift
    target_command B
    "$@"
    read -r -t 15 bytes ns <&"${SERVER[0]}"
    awk -v label="$label" -v bytes="$bytes" -v ns="$ns" '
        BEGIN {
            rate = bytes * 1e9 / ns / 1048576
            ok = ns >= 1e10 && rate > 0 && rate <= 1.05
            printf "%s call=%s errno=0 file=weights %d bytes in %.3f s, %.4f MiB/s (limit 1)\n", \
                   ok ? "ok" : "FAIL", label, bytes, ns / 1e9, rate
            exit !ok
        }'
}

# Each CLI job has more than ten seconds of work at one MiB/s. An ignored
# override or one bucket per worker would exceed the limit in this window.
mv source/weights original
dd if=/dev/urandom of=source/weights bs=4096 count=3072 2>/dev/null
sed 's/"slot":5/"slot":5,"max_rate_mib_s":1/' config > capped
sed 's/"slot":5/"slot":5,"max_rate_mib_s":8/' config > faster
sed 's/"glob":"local"/"glob":"weights"/' faster > cold
"$bin/library" format
"$bin/mlx-pack" sync
MLX_PACK_CONFIG="$tmp/capped" window pread preload "$bin/probe" rate
MLX_PACK_CONFIG="$tmp/capped" window verify "$bin/mlx-pack" verify model
MLX_PACK_CONFIG="$tmp/faster" window get "$bin/mlx-pack" get model copy --file weights --max-rate 1
cmp source/weights copy/weights
MLX_PACK_CONFIG="$tmp/cold" window sync "$bin/mlx-pack" sync --max-rate 1
cmp source/weights tree/lib/model/weights
# Zero disables a configured cap. Reject misplaced, invalid and repeated options.
MLX_PACK_CONFIG="$tmp/capped" "$bin/mlx-pack" verify model --max-rate 0
for args in 'verify model --max-rate -1' 'sync --max-rate bad' 'get model dest --max-rate 1 --max-rate 2' 'list --max-rate 2'; do
    if "$bin/mlx-pack" $args 2>invalid-rate.log; then exit 1; fi
    grep -q Usage invalid-rate.log
done
mv original source/weights
