#!/usr/bin/env bash
# tests/fm-watch-check-sweep.test.sh - fairness and per-check cadence of the watcher's
# *.check.sh sweep. Both properties must hold at once.
#
# FAIRNESS: the sweep used to exit at the FIRST check that printed output. That was safe
# only while every check was rare-firing (a merge poll prints once, on merge; the X shim
# only when a mention lands). An observed project in a live incident prints on EVERY
# sweep, and state/observe-<project>.check.sh sorts ahead of x-watch.check.sh and of
# most task ids - so every check behind it was starved for the whole incident,
# including the merge poll of the very PR dispatched to fix that incident.
# The sweep now runs every due check, enqueues every one that fired, and wakes once.
#
# PER-CHECK CADENCE: an armed observation session speeds the SWEEP up fleet-wide (30s,
# against the fleet's 300s). That used to speed up every OTHER check with it, so each
# task's merge poll shelled out to gh ten times as often, for the whole life of the
# session. A check now declares its own minimum interval ("# fm-check-interval: <secs>",
# the check contract in bin/fm-watch.sh's header) and runs no more often than that,
# whatever the sweep cadence is; a check with no declaration keeps the base cadence.
#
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
echo ran >> "$state/ran-$name"
cat "$state/$name.out"
EOF
}

# A check that runs silently (no wake) and records that it ran - the merge poll's shape.
# Declares no interval, so it must keep the BASE cadence, which is what the merge poll and
# the X shim rely on.
write_quiet_check() {  # <state> <name>
  local state=$1 name=$2
  cat > "$state/$name.check.sh" <<EOF
#!/usr/bin/env bash
echo ran >> "$state/ran-$name"
EOF
}

# A check that declares its own minimum interval - the observation shim's shape.
write_declared_check() {  # <state> <name> <interval> <output>
  local state=$1 name=$2 interval=$3 out=$4
  printf '%s\n' "$out" > "$state/$name.out"
  cat > "$state/$name.check.sh" <<EOF
#!/usr/bin/env bash
# fm-check-interval: $interval
echo ran >> "$state/ran-$name"
cat "$state/$name.out"
EOF
}

# How many times a check has run.
run_count() {  # <state> <name>
  grep -c '' "$1/ran-$2" 2>/dev/null || printf '0\n'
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

# Run the watcher with the fleet's slow BASE cadence but an armed observation session's
# fast SWEEP cadence (config/observe.env), which is the exact shape that used to amplify
# every other check.
run_watcher_observing() {  # <dir> -> the printed wake reason
  local dir=$1
  timeout 30 env \
    FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=300 FM_CHECK_TIMEOUT=10 FM_HEARTBEAT=999999 \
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

# --- a fast sweep must speed up ONLY the check that asked for it ---------------
#
# The amplification bug: config/observe.env drops the sweep to 30s (here 1s), and every
# check went with it - each task's merge poll shelled out to gh ten times as often for the
# life of the session, with the rate-limit and cost exposure that implies.

test_fast_sweep_does_not_amplify_an_undeclared_check() {
  local dir state
  dir=$(make_case per-check-interval)
  state="$dir/state"
  mkdir -p "$dir/config"
  printf 'export FM_CHECK_INTERVAL=1\n' > "$dir/config/observe.env"

  # The observation shim: declares the fast cadence it needs, and fires every sweep the
  # way an observed project in a live incident does.
  write_declared_check "$state" a-observe 1 "observe app: 2 anomalies in 5 new log lines"
  # The merge poll: declares nothing, so it must stay on the fleet's base cadence (300s).
  write_quiet_check "$state" z-merge

  run_watcher_observing "$dir" >/dev/null
  [ "$(run_count "$state" z-merge)" = "1" ] \
    || fail "the undeclared check must run on the first sweep, got $(run_count "$state" z-merge) run(s)"

  # A second watcher, one sweep later. The per-check stamps persist in state/, so the
  # cadence survives the restart exactly as .last-check does.
  sleep 2
  run_watcher_observing "$dir" >/dev/null

  [ "$(run_count "$state" a-observe)" = "2" ] \
    || fail "the observation shim must poll at its own fast cadence, got $(run_count "$state" a-observe) run(s)"
  [ "$(run_count "$state" z-merge)" = "1" ] \
    || fail "a check with no declared interval must NOT be amplified by the fast sweep (the gh rate-limit bug): it ran $(run_count "$state" z-merge) times"
  assert_present "$state/.last-check-a-observe_check_sh" \
    "the per-check cadence stamp must persist in state/ so it survives a watcher restart"
  pass "check sweep: a fast sweep speeds up only the check that declared it, not every check in the fleet"
}

# --- a declared interval is a floor, not a suggestion --------------------------

test_declared_interval_gates_a_chatty_check() {
  local dir state out
  dir=$(make_case declared-floor)
  state="$dir/state"
  write_declared_check "$state" a-observe 1 "observe app: 1 anomalies in 1 new log lines"
  # A check that declares a long interval must not run again just because the sweep does.
  write_declared_check "$state" z-slow 3600 "should not fire again"

  out=$(run_watcher_once "$state")
  assert_contains "$out" "check: " "the first sweep must run both due checks and wake"
  [ "$(run_count "$state" z-slow)" = "1" ] || fail "the slow check must run once when it is first due"

  sleep 2
  run_watcher_once "$state" >/dev/null

  [ "$(run_count "$state" z-slow)" = "1" ] \
    || fail "a check declaring a long interval must not re-run on the next sweep, got $(run_count "$state" z-slow) run(s)"
  [ "$(run_count "$state" a-observe)" = "2" ] \
    || fail "a check declaring a short interval must keep running every sweep, got $(run_count "$state" a-observe) run(s)"
  pass "check sweep: each check runs on its own declared interval, whatever the sweep cadence is"
}

# --- a stamp never outlives the check it belongs to ----------------------------
#
# The stamp is watcher-internal, so the watcher retires it. Otherwise every remover of a
# check (teardown, an X-mode opt-out, an observation stop) would have to know the
# convention, and a stamp left behind would delay a later check that reused the name.

test_orphan_stamp_is_pruned() {
  local dir state
  dir=$(make_case orphan-stamp)
  state="$dir/state"
  write_chatty_check "$state" a-observe "observe app: 1 anomalies in 1 new log lines"
  # A stamp whose check is gone - what teardown leaves behind when it removes a task.
  : > "$state/.last-check-gone-task_check_sh"

  run_watcher_once "$state" >/dev/null

  assert_absent "$state/.last-check-gone-task_check_sh" \
    "a cadence stamp whose check no longer exists must be pruned by the sweep"
  assert_present "$state/.last-check-a-observe_check_sh" \
    "a live check's stamp must survive the prune"
  pass "check sweep: a per-check cadence stamp never outlives the check it belongs to"
}

test_chatty_check_does_not_starve_a_later_check
test_every_firing_check_is_enqueued
test_last_check_marker_advances_on_a_firing_sweep
test_fast_sweep_does_not_amplify_an_undeclared_check
test_declared_interval_gates_a_chatty_check
test_orphan_stamp_is_pruned
