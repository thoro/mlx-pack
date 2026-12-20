"$bin/library" pair
"$bin/mlx-pack" sync

# No session exists yet. The initial local opens must survive a full timeout.
target_command s
start_reader startup timed offline
read_command f
read_command t
[[ $(grep -c 'target unavailable at startup' "$MLX_PACK_LOG") == 1 ]]
[[ $(grep -c 'reconnecting' "$MLX_PACK_LOG") == 1 ]]
[[ $(grep -c 'disabled' "$MLX_PACK_LOG" || true) == 0 ]]
target_command n
wait_for_event validated
target_reply t
# First snapshot, then a confirmed pin set before any application reads.
[[ $reply == '1 8 2 2' ]]
[[ $("$bin/library" pins 2>&1) == '2 '* ]]
read_command r
# Recovery must use the identity established on the delayed first connect.
target_command s
target_command r
read_command t
grep -q 'rejected .*NamespaceChanged' "$MLX_PACK_LOG"
target_reply t
[[ $reply == *' 0 0 0' ]]
target_command s
target_command n
wait_for_event validated 2
read_command r
stop_reader
target_command s
target_command r
echo 'Offline startup timed out, pinned both versions and recovered on the original descriptors'

# Stop inside the first payload. Seven additional readers arrive while down.
start_reader stream config
target_command h
read_command i
target_command w
read_command f
printf j >&3
reader_reply started
wait_for_event 'session lost'
sleep 0.15
target_command r
reader_reply
target_reply t
# One connection, six validation reads, two writes and two flushes, then
# exactly one application command for each of the eight distinct ranges.
[[ $reply == '1 14 2 2' ]]
echo "Restart and eight readers passed (controllers, reads, writes, flushes: $reply)"
# Measure idle reconnects independently of any application traffic.
for i in {2..8}; do
    target_command s
    target_command r
    wait_for_event 'validated' "$i"
    target_reply t
    [[ $reply == '1 6 2 2' ]]
done
grep 'validated' "$MLX_PACK_LOG"
stop_reader

start_reader timeout timed
target_command s
read_command t
target_command r
wait_for_event validated
read_command r
stop_reader
echo 'Timed out with EIO, then recovered in the background'

start_reader identity timed
target_command s
target_command n
read_command t
grep -q 'rejected .*NamespaceChanged' "$MLX_PACK_LOG"
target_reply t
[[ $reply == *' 0 0 0' ]]
target_command s
target_command r
wait_for_event validated
read_command r
stop_reader
echo 'Changed namespace UUID rejected before any block I/O'

start_reader failover multipath
target_command s
target_command x
read_command t
grep -q "rejected .*:$alternate NamespaceChanged" "$MLX_PACK_LOG"
target_reply t
[[ $reply == *' 0 0 0' ]]
target_command s
target_command a
wait_for_event validated
read_command r
target_reply t
[[ $reply == '1 8 2 2' ]]
# The worker must also resume renewing the complete set over path two.
read -r pins beat < <(alternate_writer pins 2>&1)
[[ $pins == 2 ]]
sleep 31
read -r pins renewed < <(alternate_writer pins 2>&1)
[[ $pins == 2 && $renewed -gt $beat ]]
stop_reader
target_command s
target_command e
start_reader anonymous timed
target_command s
target_command e
read_command r
stop_reader
target_command s
target_command r
echo 'Second path and targets without namespace identifiers passed'

# Exercise the production 30 s heartbeat and its full 90 s protection period.
sed 's/"io_timeout_s":2/"io_timeout_s":150/' timed > long
start_reader expired long
target_command s
target_command a
wait_for_event 'session lost'
# This call must stay asleep until it can recheck its own PackRef.
printf g >&3
echo 'Waiting for both real reader pins to expire'
sleep 91
alternate_writer collect
target_command s
target_command r
wait_for_event validated
reader_reply
target_reply t
[[ $reply == '1 7 2 2' ]]
[[ $(grep -c 'session lost' "$MLX_PACK_LOG") == 1 ]]
grep -q 'reconnecting .*attempt=6$' "$MLX_PACK_LOG"
[[ $(grep -c 'pack version gone' "$MLX_PACK_LOG") == 1 ]]
[[ $(grep -c 'read failed' "$MLX_PACK_LOG" || true) == 0 ]]
[[ $("$bin/library" pins 2>&1) == '1 '* ]]
stop_reader
echo 'Reclaimed extents overwritten, stale descriptor denied, surviving file readable'

# Reformat with the same namespace identity, geometry and pack names.
"$bin/library" pair
"$bin/mlx-pack" sync
start_reader reformatted timed
target_command s
target_command a
alternate_writer pair
target_command s
target_command r
read_command t
grep -q 'rejected .*LibraryChanged' "$MLX_PACK_LOG"
target_reply t
read -r admins reads writes flushes <<<"$reply"
[[ $reads -gt 0 && $reads == "$admins" && $writes == 0 && $flushes == 0 ]]
stop_reader
echo 'Reformatted library rejected after reading only the superblocks'

# The previous index still names the original library. Starting offline must
# not trust a replacement with matching paths, pack refs and file sizes.
target_command s
start_reader startup_changed timed offline
target_command r
read_command t
grep -q 'rejected .*LibraryChanged' "$MLX_PACK_LOG"
target_reply t
read -r admins reads writes flushes <<<"$reply"
[[ $admins -gt 0 && $reads == $((admins * 2)) && $writes == 0 && $flushes == 0 ]]
stop_reader
echo 'Delayed first connection rejected a reformatted library without writing pins'
