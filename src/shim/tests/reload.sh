# Two listeners share a namespace. Only this file changes under the reader.
replace_config() {
    cp "$1" replacement.json
    mv -f replacement.json live
}
count_event() {
    [[ $(grep -c "$1" "$MLX_PACK_LOG" || true) == "$2" ]]
}
start_move_reader() {
    replace_config timed
    start_reader "$1" live
}
rss_kib() {
    if [[ $OSTYPE == darwin* ]]; then
        ps -o rss= -p "$client" | awk '{print $1}'
    else
        awk '/^Rss:/ {print $2}' "/proc/$client/smaps_rollup"
    fi
}

if [[ $EUID == 0 ]]; then
    effective=$(awk '/^CapEff:/ {print $2}' /proc/self/status)
    (( (16#$effective & 2) != 0 ))
    echo "Reload tests running as root with effective capabilities $effective"
fi
"$bin/library" pair
"$bin/mlx-pack" sync
sed "s/\"trsvcid\":$port/\"trsvcid\":$alternate/" timed > second
sed 's/:memory"/:moved","nsid":7/' second > moved
sed "s/\"trsvcid\":$port},{\"traddr\":\"127.0.0.1\",\"trsvcid\":$alternate/\"trsvcid\":$alternate},{\"traddr\":\"127.0.0.1\",\"trsvcid\":$port/" multipath > reversed

# The old export is still live at publication. Correlate pread durations
# with the successful validation pass using the same monotonic clock.
target_command b
start_move_reader planned
read_command M
replace_config second
wait_for_event 'move done'
read_command r
target_reply v
read -r admins reads writes flushes <<<"$reply"
[[ $admins == 1 && $reads -gt 6 && $writes == 2 && $flushes == 2 ]]
target_command s
read_command r
read_command E
count_event 'config reloaded target=lib paths=1 move=true' 1
count_event 'move started' 1
count_event 'move done' 1
count_event 'session lost' 0
grep 'move done' "$MLX_PACK_LOG"
read -r begin took < <(sed -n 's/.*start_us=\([0-9]*\) in \([0-9]*\) us/\1 \2/p' "$MLX_PACK_LOG")
awk -v start="$begin" -v end="$((begin + took))" '
    $1 <= end && $2 >= start {
        n++
        if ($2 - $1 > longest) longest = $2 - $1
        if ($1 >= start && $2 <= end) inside++
    }
    END {
        print n+0, "overlapping reads,", inside+0, "entirely inside move, longest", longest+0, "us"
        if (!n) exit 1
    }' samples
# Replacing the config cannot let a second reader overwrite our pins.
if [[ $OSTYPE == darwin* ]]; then
    MLX_PACK_CONFIG="$tmp/live" MLX_PACK_LOG="$tmp/duplicate.log" preload "$bin/probe" disabled
else
    MLX_PACK_CONFIG="$tmp/live" MLX_PACK_LOG="$tmp/duplicate.log" preload "$bin/calls" disabled
fi
grep -q 'host.slot already in use' duplicate.log
stop_reader
target_command r

# Interrupt one outstanding command, then start seven more within the
# two-second read deadline. The prior config contains no second address.
start_move_reader immediate
sleep 0.2
target_command h
read_command i
since=$("$bin/reconnect" now)
replace_config second
target_command w
printf j >&3
reader_reply started
reader_reply
elapsed=$(( $("$bin/reconnect" now) - since ))
[[ $elapsed -lt 2000 ]]
count_event 'session lost' 1
count_event 'validated' 1
count_event 'move started' 0
stop_reader
target_command r
echo "Loss during rename recovered eight reads in $elapsed ms"

# Preference changes are for the next connection. Prove that the second
# listener has seen no new connections until the current endpoint is gone.
target_reply v
before=$reply
start_move_reader listed
replace_config multipath
wait_for_event 'paths=2 move=false'
replace_config reversed
wait_for_event 'paths=2 move=false' 2
read_command r
target_reply v
[[ $reply == "$before" ]]
count_event 'move started' 0
replace_config second
wait_for_event 'move done'
read_command r
count_event 'move started' 1
stop_reader
target_command z
echo 'Both path orders retained the live export until removal'

# Reject a wrong UUID before any block I/O. Wait for a second attempt to
# prove rejection logs are suppressed during backoff. Then change all
# three settings while keeping the same target name.
target_command u
start_move_reader rejected
replace_config second
wait_for_event 'move rejected .*NamespaceChanged'
sleep 1.4
target_reply v
read -r admins reads writes flushes <<<"$reply"
[[ $admins -ge 2 && $reads == 0 && $writes == 0 && $flushes == 0 ]]
count_event 'move rejected' 1
read_command r
target_command z
target_command m
replace_config moved
wait_for_event 'move done target=lib nsid=7'
target_command s
read_command r
count_event 'session lost' 0
stop_reader
target_command z
target_command r
echo 'Wrong namespace rejected once, new address, NQN and namespace number applied'

# A live move must reject the entire candidate if even one pinned version
# is missing. Offline recovery may mark a version gone, but a move may not.
target_command c
alternate_writer remove
[[ $(alternate_writer gc 2>&1) == 0 ]]
start_move_reader divergent
replace_config second
wait_for_event 'move rejected .*PackChanged'
read_command r
count_event 'pack version gone' 0
replace_config multipath
wait_for_event 'paths=2 move=false'
target_command z
read_command r
count_event 'move done' 0
stop_reader
echo 'Kept both original handles after rejecting a copy with a missing pack'

# A failed planned attempt must not delay recovery if A dies in backoff.
start_move_reader interrupted
replace_config second
wait_for_event 'move rejected .*PathLost'
read_command r
target_command b
target_command s
read_command r
wait_for_event validated
count_event 'session lost' 1
stop_reader
target_command r
echo 'Loss during move backoff recovered on the new address'

# Observe each failure on more than one poll. Two successive truncations
# share an inode and error, so error-name-only suppression misses a change.
start_move_reader invalid
printf '{bad}' > replacement.json
mv replacement.json live
wait_for_event 'config ignored' 1
sleep 1.2
read_command r
printf '{"targets":' > live
wait_for_event 'config ignored' 2
sleep 1.2
read_command r
printf '{' > live
wait_for_event 'config ignored' 3
sleep 1.2
read_command r
# The internal guard must refuse even a symlink to a marked file as root.
ln -s "$tmp/tree/lib/model/weights" replacement.json
mv -f replacement.json live
wait_for_event 'config ignored' 4
sleep 1.2
# Linux's internal opens also pass through the guard. On Darwin libSystem
# calls from inside the interposer are original calls and mode 0000 denies it.
if [[ $OSTYPE != darwin* ]]; then count_event 'internal placeholder open refused' 1; fi
read_command r
rm live
wait_for_event 'config ignored .*FileNotFound'
sleep 1.2
read_command r
{ head -1 timed; echo '"targets":{},"packs":{}}'; } > removed
replace_config removed
wait_for_event 'config ignored removed target=lib'
sleep 1.2
read_command r
count_event 'config ignored' 6
# Force recovery while the target is missing from otherwise valid JSON.
printf d >&"${SERVER[1]}"
sleep 0.1
read_command r
wait_for_event validated
count_event 'config ignored' 6
# A valid replacement can update paths alongside restart-only changes.
sed -e 's/"slot":5/"slot":6/' -e 's@/tree"@/other"@' -e 's/"io_timeout_s":2/"io_timeout_s":1/' \
    -e 's/"targets":{"lib":\(.*\)},$/"targets":{"extra":\1,"lib":\1},/' second > settings
replace_config settings
wait_for_event 'move done'
read_command r
sed "s/\"trsvcid\":$alternate/\"trsvcid\":$alternate},{\"traddr\":\"127.0.0.1\",\"trsvcid\":$port/g" settings > settings2
replace_config settings2
wait_for_event 'paths=2 move=false'
for cause in host tree_root io_timeout_s 'new target=extra'; do
    count_event "config ignored $cause" 1
done
count_event 'config ignored' 10
count_event 'move done' 1
stop_reader
echo 'Kept the last good paths through malformed, truncated and missing config and a removed target'

# Warm both paths and their worker stacks. Wait for every rename to be
# observed so a quick burst coalesced by the poller cannot pass this test.
start_move_reader churn
read_command S
for i in {1..4}; do
    if ((i%2)); then replace_config second; else replace_config timed; fi
    wait_for_event 'move done' "$i"
done
before=$(rss_kib)
for i in {5..204}; do
    if ((i%2)); then replace_config second; else replace_config timed; fi
    sleep 0.8
    wait_for_event 'move done' "$i"
    if ((i == 104)); then middle=$(rss_kib); fi
done
after=$(rss_kib)
echo "Reader RSS over 200 moves (KiB) $before -> $middle -> $after"
if [[ $OSTYPE == darwin* ]]; then
    # Darwin ps counts resident pages differently from Linux smaps.
    [[ $after -lt 262144 ]]
else
    [[ $after -lt $((before + 1024)) ]]
fi
count_event 'config reloaded' 204
count_event 'session lost' 0
count_event 'move rejected' 0
read_command E
stop_reader

# Use a different writer slot to tombstone and collect one pinned pack.
start_move_reader pins
replace_config second
wait_for_event 'move done'
target_command s
read -r pins beat < <(alternate_writer pins 2>&1)
[[ $pins == 2 ]]
alternate_writer remove
[[ $(alternate_writer gc 2>&1) == 1 ]]
sleep 31
read -r pins renewed < <(alternate_writer pins 2>&1)
[[ $pins == 2 && $renewed -gt $beat ]]
read_command r
stop_reader
[[ $(alternate_writer pins 2>&1) == '0 '* ]]
[[ $(alternate_writer gc 2>&1) == 0 ]]
echo 'Moved pins survived collection and renewed through the second export'
