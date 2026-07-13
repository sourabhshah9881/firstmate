#!/usr/bin/env bash
# tests/fm-watch-check-sweep.test.sh - fairness of the watcher's *.check.sh sweep.
#
# The sweep used to exit at the FIRST check that printed output. That was safe only
# while every check was rare-firing (a merge poll prints once, on merge; the X shim
# only when a mention lands). An observed project in a live incident prints on EVERY
# sweep, and state/observe-<project>.check.sh sorts ahead of x-watch.check.sh and of
# most task ids - so every check behind it was starved for the whole incident,
# including the merge poll of the very PR dispatched to fix that incident.
#
# The sweep now runs every due check, enqueues every one that fired, and wakes once.
# These are real watcher processes: the sweep lives in the watcher's main loop, so a
# sourced-function unit could not observe it.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-check-sweep-tests)

# A check that prints (a wake) and records that it ran.
write_chatty_check() {  # <state> <name> <output>
  local state=$1 name=$2 out=$3
  printf '%s\n' "$out" > "$state/$name.out"
  cat > "$state/$name.check.sh" <<EOF
#!/usr/bin/env bash
: >> "$state/ran-$name"
cat "$state/$name.out"
EOF
}

# A check that runs silently (no wake) and records that it ran - the merge poll's shape.
write_quiet_check() {  # <state> <name>
  local state=$1 name=$2
  cat > "$state/$name.check.sh" <<EOF
#!/usr/bin/env bash
: >> "$state/ran-$name"
EOF
}

# Run the watcher until its first wake. The sweep is due immediately (no .last-check),
# so this returns within a poll cycle.
run_watcher_once() {  # <state> -> the printed wake reason
  local state=$1
  timeout 30 env \
    FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_CHECK_TIMEOUT=10 FM_HEARTBEAT=999999 \
    "$WATCH" 2>/dev/null
}

queued_check_keys() {  # <state> -> the key column of every queued check record
  local state=$1
  awk -F'\t' '$3 == "check" { print $4 }' "$state/.wake-queue" 2>/dev/null
}

# --- a chatty check must not starve the checks that sort after it -------------

test_chatty_check_does_not_starve_a_later_check() {
  local dir state out
  dir=$(make_case fairness)
  state="$dir/state"
  # "a-observe" sorts before "z-merge", exactly as observe-<project>.check.sh sorts
  # ahead of a PR-ready task's own check in the real state dir.
  write_chatty_check "$state" a-observe "observe app: 2 anomalies in 5 new log lines"
  write_quiet_check "$state" z-merge

  out=$(run_watcher_once "$state")

  assert_contains "$out" "check: " "the chatty check must still wake the supervisor"
  assert_contains "$out" "observe app:" "the wake must carry the firing check's output"
  assert_present "$state/ran-a-observe" "the chatty check must have run"
  assert_present "$state/ran-z-merge" \
    "a check sorting after a check that fires on every sweep must still run (the starvation bug)"
  pass "check sweep: a check that fires every sweep does not starve the checks behind it"
}

# --- every firing check is enqueued, not just the first ----------------------

test_every_firing_check_is_enqueued() {
  local dir state out keys count
  dir=$(make_case enqueue-all)
  state="$dir/state"
  write_chatty_check "$state" a-observe "observe app: 1 anomalies in 1 new log lines"
  write_chatty_check "$state" z-task "PR merged"

  out=$(run_watcher_once "$state")

  keys=$(queued_check_keys "$state")
  count=$(printf '%s\n' "$keys" | grep -c . || true)
  [ "$count" -eq 2 ] || fail "expected both firing checks queued, got $count record(s): $keys"
  printf '%s\n' "$keys" | grep -q 'a-observe.check.sh' || fail "the first firing check must be queued"
  printf '%s\n' "$keys" | grep -q 'z-task.check.sh' || fail "the second firing check must be queued too"
  # The queue is the lossless record; the printed reason stays one wake and names the rest.
  assert_contains "$out" "more check(s) queued" "the wake line must say more checks are queued"
  pass "check sweep: every check that fired is enqueued durably, and the wake names the rest"
}

# --- the cadence marker still advances exactly once per sweep ----------------

test_last_check_marker_advances_on_a_firing_sweep() {
  local dir state
  dir=$(make_case last-check)
  state="$dir/state"
  write_chatty_check "$state" a-observe "observe app: 1 anomalies in 1 new log lines"

  run_watcher_once "$state" >/dev/null

  assert_present "$state/.last-check" \
    "a firing sweep must still advance the check cadence marker, so it survives the wake exit"
  pass "check sweep: the .last-check cadence marker advances on a sweep that fired"
}

test_chatty_check_does_not_starve_a_later_check
test_every_firing_check_is_enqueued
test_last_check_marker_advances_on_a_firing_sweep
