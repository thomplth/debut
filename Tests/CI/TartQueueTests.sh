#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."

failures=0
fail() {
    echo "FAIL: $1" >&2
    failures=$((failures + 1))
}

queue_lib="scripts/tart-queue.sh"
[[ -f "$queue_lib" ]] || { echo "FAIL: missing $queue_lib" >&2; exit 1; }

work="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$work"' EXIT
export DEBUT_TART_QUEUE_DIR="$work/queue"
export DEBUT_TART_QUEUE_POLL=0.1

wait_until() {
    for _ in {1..300}; do
        "$@" && return
        sleep 0.1
    done
    fail "timed out waiting for: $*"
}

has_joined() { grep -qx "owner=$1" "$DEBUT_TART_QUEUE_DIR"/*.ticket 2>/dev/null; }
exists() { [[ -e "$1" ]]; }

# A job holds the queue until the file $2 exists and logs its start and end. Always run it with
# `&`, so the job itself is the process that owns the ticket and `$!` names it.
queue_job() {
    # shellcheck source=/dev/null
    source "$queue_lib"
    trap tart_queue_leave EXIT
    tart_queue_enter "job $1" >/dev/null
    echo "start $1" >> "$work/log"
    wait_until exists "$2"
    echo "end $1" >> "$work/log"
    # bash 3.2 skips an EXIT trap when a backgrounded function returns normally.
    tart_queue_leave
}

# Arrival order is service order, and no two jobs overlap.
: > "$work/log"
for job in 1 2 3; do
    queue_job "$job" "$work/release" &
    wait_until has_joined "job $job"
done
touch "$work/release"
wait
expected=$'start 1\nend 1\nstart 2\nend 2\nstart 3\nend 3'
[[ "$(<"$work/log")" == "$expected" ]] \
    || fail "queued jobs overlapped or ran out of order: $(tr '\n' ',' < "$work/log")"
[[ -z "$(ls "$DEBUT_TART_QUEUE_DIR"/*.ticket 2>/dev/null)" ]] \
    || fail "finished jobs left tickets behind"

# A ticket whose owner has exited does not block the line.
/usr/bin/true & dead_pid=$!
wait "$dead_pid"
mkdir -p "$DEBUT_TART_QUEUE_DIR"
printf 'pid=%s\nstart=Thu Jan  1 00:00:00 1970\ncreated=0\nowner=dead\n' "$dead_pid" \
    > "$DEBUT_TART_QUEUE_DIR/00000000000000001-0000001.ticket"
# A live PID with another process's start time is a recycled PID, not the owner.
printf 'pid=%s\nstart=Thu Jan  1 00:00:00 1970\ncreated=0\nowner=recycled\n' "$$" \
    > "$DEBUT_TART_QUEUE_DIR/00000000000000002-0000002.ticket"
: > "$work/log"
queue_job 4 "$work/release" &
job_pid=$!
for _ in {1..300}; do [[ -s "$work/log" ]] && break; sleep 0.1; done
[[ -s "$work/log" ]] || fail "a dead or recycled owner's ticket blocked the queue"
wait "$job_pid" 2>/dev/null || true
[[ ! -e "$DEBUT_TART_QUEUE_DIR/00000000000000001-0000001.ticket" ]] || fail "a dead owner's ticket was not pruned"
[[ ! -e "$DEBUT_TART_QUEUE_DIR/00000000000000002-0000002.ticket" ]] || fail "a recycled PID kept a dead run's place"

# A killed waiter cannot strand the jobs behind it, and a waiter never displaces the head.
: > "$work/log"
rm "$work/release"
queue_job holder "$work/release" &
wait_until has_joined "job holder"
queue_job victim "$work/release" & victim=$!
wait_until has_joined "job victim"
queue_job after "$work/release" &
wait_until has_joined "job after"
kill -9 "$victim" 2>/dev/null || true
touch "$work/release"
wait 2>/dev/null || true
grep -q 'start victim' "$work/log" && fail "a killed waiter still ran"
[[ "$(head -1 "$work/log")" == "start holder" ]] || fail "the head lost its turn to a waiter"
grep -q 'start after' "$work/log" || fail "a killed waiter stranded the job behind it"

# Another process can misjudge a live waiter dead from one bad `ps` read and prune its ticket.
# The waiter keeps its place instead of abandoning the run.
: > "$work/log"
rm -f "$DEBUT_TART_QUEUE_DIR"/*.ticket
rm "$work/release"
queue_job holder "$work/release" &
wait_until has_joined "job holder"
queue_job pruned "$work/release" &
wait_until has_joined "job pruned"
pruned_ticket="$(ls "$DEBUT_TART_QUEUE_DIR"/*.ticket | tail -1)"
# Keep pruning for a while, so a removal also lands between the waiter's own checks.
for _ in {1..50}; do rm -f "$pruned_ticket"; sleep 0.01; done
touch "$work/release"
wait 2>/dev/null || true
expected=$'start holder\nend holder\nstart pruned\nend pruned'
[[ "$(<"$work/log")" == "$expected" ]] \
    || fail "a waiter whose ticket was pruned lost its run: $(tr '\n' ',' < "$work/log")"

# Leaving removes only the caller's own ticket.
(
    source "$queue_lib"
    tart_queue_enter "mine" >/dev/null
    printf 'pid=%s\nstart=%s\ncreated=0\nowner=other\n' "$$" "$(tart_queue_start_time "$$")" \
        > "$DEBUT_TART_QUEUE_DIR/99999999999999999-9999999.ticket"
    tart_queue_leave
)
[[ -e "$DEBUT_TART_QUEUE_DIR/99999999999999999-9999999.ticket" ]] || fail "leaving removed another owner's ticket"
rm -f "$DEBUT_TART_QUEUE_DIR"/*.ticket

# Waiting is reported with position and the running owner, separately from execution.
(
    source "$queue_lib"
    trap tart_queue_leave EXIT
    tart_queue_enter "long run" >/dev/null
    wait_until grep -qs position "$work/wait-output"
) &
wait_until has_joined "long run"
(source "$queue_lib"; trap tart_queue_leave EXIT; tart_queue_enter "short run") > "$work/wait-output"
wait
wait_output="$(<"$work/wait-output")"
grep -q 'position 2 of 2; running: long run' <<< "$wait_output" \
    || fail "a waiter did not report its position and the running owner: $wait_output"
grep -q 'acquired after' <<< "$wait_output" || fail "a waiter did not report how long it waited"

# Every script that boots the shared Debut VM joins the queue before touching the guest.
for script in scripts/tart-e2e.sh scripts/tart-performance.sh scripts/demo-capture.sh scripts/tart-update-e2e.sh; do
    grep -q 'source .*tart-queue\.sh' "$script" || { fail "$script does not use the Tart queue"; continue; }
    enter_line="$(grep -n 'tart_queue_enter' "$script" | head -1 | cut -d: -f1)"
    # tart-e2e.sh defines its boot helper above the entry point; what matters is the call.
    if [[ "$script" == scripts/tart-e2e.sh ]]; then
        boot_line="$(grep -n '^    start_vm$' "$script" | head -1 | cut -d: -f1)"
    else
        boot_line="$(grep -n 'tart run ' "$script" | head -1 | cut -d: -f1)"
    fi
    stop_line="$(grep -n 'tart stop' "$script" | head -1 | cut -d: -f1 || true)"
    [[ -n "$enter_line" && -n "$boot_line" ]] && (( enter_line < boot_line )) \
        || fail "$script boots the guest before it holds the queue"
    if [[ -n "$stop_line" && "$script" != scripts/tart-e2e.sh ]] && (( stop_line < enter_line )); then
        fail "$script stops a guest before it holds the queue"
    fi
done

# `stop` would kill another task's guest mid-run, so it refuses while someone else holds the queue.
stub="$work/bin"
mkdir -p "$stub"
printf '#!/bin/bash\necho "$*" >> "%s/tart-calls"\nexit 0\n' "$work" > "$stub/tart"
chmod +x "$stub/tart"
(
    source "$queue_lib"
    trap tart_queue_leave EXIT
    tart_queue_enter "busy run" >/dev/null
    wait_until exists "$work/stop-returned"
) &
wait_until has_joined "busy run"
set +e
stop_output="$(PATH="$stub:$PATH" scripts/tart-e2e.sh stop 2>&1)"
stop_status=$?
set -e
touch "$work/stop-returned"
wait
(( stop_status != 0 )) || fail "stop succeeded while another run held the queue"
grep -q 'busy run' <<< "$stop_output" || fail "stop did not name the run it protected: $stop_output"
grep -q '^stop' "$work/tart-calls" 2>/dev/null && fail "stop reached tart while another run held the queue"

# An idle guest is not free: its WindowServer spins at ~100% (KHA-838), and every run cold-boots
# the guest anyway. Leaving the queue stops it while the ticket still guarantees it is ours.
printf '#!/bin/bash\necho "$* tickets=$(ls "%s"/*.ticket 2>/dev/null | wc -l | tr -d " ")" >> "%s/tart-calls"\nexit 1\n' \
    "$DEBUT_TART_QUEUE_DIR" "$work" > "$stub/tart"
: > "$work/tart-calls"
(
    source "$queue_lib"
    tart_queue_enter "finished run" >/dev/null
    PATH="$stub:$PATH" tart_queue_leave_stopping_vm debut-test-vm
    [[ -z "$TART_QUEUE_TICKET" ]] || echo "ticket kept" >> "$work/tart-calls"
)
[[ "$(<"$work/tart-calls")" == "stop debut-test-vm tickets=1" ]] \
    || fail "leaving the queue did not stop the guest while holding the ticket: $(<"$work/tart-calls")"
[[ -z "$(ls "$DEBUT_TART_QUEUE_DIR"/*.ticket 2>/dev/null)" ]] \
    || fail "a failed stop kept the ticket"

# A caller that never reached the head of the queue must not stop another task's guest.
: > "$work/tart-calls"
(
    source "$queue_lib"
    PATH="$stub:$PATH" tart_queue_leave_stopping_vm debut-test-vm
)
[[ ! -s "$work/tart-calls" ]] || fail "a caller without a ticket stopped the guest"

# DEBUT_TART_KEEP_WARM keeps the guest up for inspecting it after a run.
: > "$work/tart-calls"
(
    source "$queue_lib"
    tart_queue_enter "inspected run" >/dev/null
    DEBUT_TART_KEEP_WARM=1 PATH="$stub:$PATH" tart_queue_leave_stopping_vm debut-test-vm
)
[[ ! -s "$work/tart-calls" ]] || fail "DEBUT_TART_KEEP_WARM=1 still stopped the guest"
[[ -z "$(ls "$DEBUT_TART_QUEUE_DIR"/*.ticket 2>/dev/null)" ]] \
    || fail "keeping the guest warm kept the ticket"

# Every script that boots the shared guest stops it again on the way out.
for script in scripts/tart-e2e.sh scripts/tart-performance.sh scripts/demo-capture.sh; do
    grep -q 'tart_queue_leave_stopping_vm "\$VM_NAME"' "$script" \
        || fail "$script leaves the guest running after it releases the queue"
done

if (( failures > 0 )); then
    exit 1
fi
echo "PASS: Tart queue contract"
