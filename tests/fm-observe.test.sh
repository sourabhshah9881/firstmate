#!/usr/bin/env bash
# Tests for bin/fm-observe.sh: discovering running projects, and sampling an observed
# project's log on the watcher's check contract.
#
# The contract under test is the one the watcher enforces (fm-watch.sh run_check):
# a check prints ONE line iff firstmate should wake, and prints NOTHING otherwise.
# Silence while the project behaves is the whole point - it is what makes observation
# cost zero tokens and keeps it from strangling the supervision loop - so the quiet
# cases below are load-bearing assertions, not filler.
#
# Matrix:
#   list     (a) a live process with cwd under projects/<name> reads as running
#            (b) a project with nothing running reads as not running, not an error
#   arm      (c) writes the session + an executable check shim, refuses an unknown
#                project, and refuses a follow-style source that would never return
#            (d) starts at the current end of the log (no history flood on arm)
#   poll     (e) nothing new            -> silent
#            (f) benign traffic only    -> silent
#            (g) --ignore'd lines only  -> silent
#            (h) an anomaly             -> exactly one line + a payload holding it
#            (i) an --event line        -> surfaced (the constraint-discrepancy case)
#            (j) already-consumed lines -> silent (cursor advanced)
#            (k) a cmd: rolling window  -> only genuinely new lines surface
#            (l) an unreachable source  -> reported once, then silent
#            (m) every recorded pid dead-> reported once, then silent
#            (n) silence past --silence -> reported once
#   stop     (o) removes the shim and session state, keeps the findings journal
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

OBSERVE="$ROOT/bin/fm-observe.sh"
TMP_ROOT=$(fm_test_tmproot fm-observe-tests)

# Guard noise (this suite runs from a branch checkout) is stderr-only; every
# assertion here reads stdout, which is the watcher's actual check channel.
observe() { FM_HOME="$HOME_DIR" "$OBSERVE" "$@" 2>/dev/null; }

# Run the generated shim exactly as fm-watch.sh's run_check does: bash <script>,
# stdout is the wake payload. Testing through the shim (not through `poll`) is
# deliberate - it proves the artifact the watcher actually executes.
check() { bash "$HOME_DIR/state/observe-$1.check.sh" 2>/dev/null; }

new_home() {  # <name> -> a fresh firstmate home with two project clones
  HOME_DIR="$TMP_ROOT/$1"
  mkdir -p "$HOME_DIR"/state "$HOME_DIR"/data "$HOME_DIR"/projects/app "$HOME_DIR"/projects/idle
  LOG="$HOME_DIR/projects/app/bot.log"
  : > "$LOG"
}

nlines() { printf '%s' "$1" | grep -c '' || true; }

# --- (a)(b) discovery -------------------------------------------------------

new_home discovery
if [ -d /proc ] || command -v lsof >/dev/null 2>&1; then
  ( cd "$HOME_DIR/projects/app" && exec sleep 30 ) &
  APP_PID=$!
  # Give the kernel a moment to publish the new process's cwd.
  sleep 0.3
  out=$(observe list)
  kill "$APP_PID" 2>/dev/null || true
  wait "$APP_PID" 2>/dev/null || true

  app_row=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "app"')
  idle_row=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "idle"')
  assert_contains "$app_row" "yes" "(a) a live process with cwd under projects/app must read as running"
  assert_contains "$app_row" "$APP_PID" "(a) the running project's pid must be reported"
  assert_contains "$idle_row" "no" "(b) a project with nothing running must read as not running"
  assert_not_contains "$idle_row" "yes" "(b) an idle project must not be reported as running"
  pass "list: reports a live project as running and an idle one as not running"

  # A captain's own terminal parked in a clone is NOT a running app. A login shell sets
  # argv[0] to "-zsh", which slipped past an argv[0]-basename filter and reported a dead
  # project as running when this was first run against a real fleet.
  ( cd "$HOME_DIR/projects/idle" && exec -a "-zsh" sleep 30 ) &
  SHELL_PID=$!
  sleep 0.3
  out=$(observe list)
  kill "$SHELL_PID" 2>/dev/null || true
  wait "$SHELL_PID" 2>/dev/null || true

  idle_row=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "idle"')
  assert_contains "$idle_row" "no" "(b) a login shell (-zsh) in a clone must not read as a running project"
  pass "list: an interactive login shell parked in a clone is not a running project"

  # Firstmate's own toolbelt running inside a clone is not the project running either.
  # Run against a real fleet, `treehouse get` in a clone reported a stopped bot as live.
  ( cd "$HOME_DIR/projects/idle" && exec -a treehouse sleep 30 ) &
  TOOL_PID=$!
  sleep 0.3
  out=$(observe list)
  kill "$TOOL_PID" 2>/dev/null || true
  wait "$TOOL_PID" 2>/dev/null || true

  idle_row=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "idle"')
  assert_contains "$idle_row" "no" "(b) firstmate's own tooling in a clone must not read as a running project"
  pass "list: firstmate's own tooling running in a clone is not a running project"
else
  pass "list: skipped (no /proc and no lsof on this host)"
fi

# --- (c) arm: artifacts and refusals ----------------------------------------

new_home arm
out=$(observe arm app --source "file:$LOG")
assert_contains "$out" "armed: app" "(c) arm must confirm the project is now observed"
assert_present "$HOME_DIR/state/observe-app.check.sh" "(c) arm must write the check shim the watcher runs"
assert_present "$HOME_DIR/state/observe-app/session" "(c) arm must write the session file"
[ -x "$HOME_DIR/state/observe-app.check.sh" ] || fail "(c) the check shim must be executable"
assert_grep "poll" "$HOME_DIR/state/observe-app.check.sh" "(c) the shim must delegate to fm-observe.sh poll"
assert_grep "source=file:$LOG" "$HOME_DIR/state/observe-app/session" "(c) the session must record its source"

observe arm nosuch --source "file:$LOG" >/dev/null 2>&1 \
  && fail "(c) arm must refuse a project with no clone"

# A follow-style source never returns, so it can never yield a bounded window.
for spec in "tail -f $LOG" "docker logs -f app" "journalctl --follow -u app"; do
  observe arm app --source "cmd:$spec" >/dev/null 2>&1 \
    && fail "(c) arm must refuse the follow-style source: $spec"
done
# ...but an unrelated -f (curl's fail flag) must NOT trip that guard.
observe arm app --source "cmd:curl -sSf http://127.0.0.1:1/logs" >/dev/null 2>&1 \
  || fail "(c) arm must accept a bounded source whose flags merely contain -f"
pass "arm: writes an executable shim and session, refuses unknown projects and follow-style sources"

# --- (d)(e)(f)(g)(h)(i)(j) file source --------------------------------------

new_home file
printf 'INFO boot\nINFO ready\n' > "$LOG"
observe arm app --source "file:$LOG" --event 'opened position' --ignore 'heartbeat' >/dev/null

out=$(check app)
[ -z "$out" ] || fail "(d) arming must start at the end of the log, not replay its history: got '$out'"
pass "arm: starts at the current end of the log so history never floods the watcher"

out=$(check app)
[ -z "$out" ] || fail "(e) a poll with nothing new must print nothing: got '$out'"

printf 'INFO tick\nINFO tick\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(f) benign traffic must be absorbed silently: got '$out'"

printf 'DEBUG heartbeat ok\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(g) an --ignore'd line must be absorbed silently: got '$out'"
pass "poll: silent when nothing is new, when traffic is benign, and when lines are ignored"

printf 'ERROR order rejected: insufficient margin\n' >> "$LOG"
out=$(check app)
[ -n "$out" ] || fail "(h) an anomaly must wake firstmate"
[ "$(nlines "$out")" = "1" ] || fail "(h) a wake must be exactly ONE line (the check contract): got '$out'"
assert_contains "$out" "observe app:" "(h) the wake line must name the observed project"
assert_contains "$out" "anomalies" "(h) the wake line must say what it found"

payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_present "$HOME_DIR/$payload" "(h) the wake line must point at a payload that exists"
assert_grep "ERROR order rejected" "$HOME_DIR/$payload" "(h) the payload must carry the offending log line"

out=$(check app)
[ -z "$out" ] || fail "(j) consumed lines must not surface twice: got '$out'"
pass "poll: an anomaly wakes once with one line and a payload, and does not repeat"

# An --event line is not an error: it is behavior firstmate judges against the
# project's declared constraints. This is the discrepancy case the skill exists for.
printf 'INFO opened position NIFTY (3 open, max 2)\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(i) an event line must wake with exactly one line: got '$out'"
assert_contains "$out" "events" "(i) the wake line must report the event count"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep "opened position" "$HOME_DIR/$payload" "(i) the payload must carry the behavior line to judge"
pass "poll: a behavior (--event) line surfaces even though it is not an error"

# --- (k) cmd source: rolling window dedupe ----------------------------------

new_home cmd
WINDOW="$HOME_DIR/window.txt"
printf 'INFO a\nINFO b\nINFO c\n' > "$WINDOW"
observe arm app --source "cmd:cat $WINDOW" >/dev/null

out=$(check app)
[ -z "$out" ] || fail "(k) an unchanged rolling window must re-emit nothing: got '$out'"

printf 'ERROR boom\n' >> "$WINDOW"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(k) a genuinely new line in the window must wake once: got '$out'"
assert_contains "$out" "1 anomalies in 1 new log lines" "(k) only the new line counts as new"

out=$(check app)
[ -z "$out" ] || fail "(k) the same window must not re-wake after being consumed: got '$out'"
pass "poll: a cmd: rolling window surfaces only genuinely new lines"

# --- (l) unreachable source -------------------------------------------------

new_home unreachable
observe arm app --source "cmd:exit 7" >/dev/null
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(l) an unreachable source must wake once: got '$out'"
assert_contains "$out" "log source unreachable" "(l) the wake must say the source is unreachable"
out=$(check app)
[ -z "$out" ] || fail "(l) an unreachable source must not re-wake every cycle: got '$out'"
pass "poll: an unreachable log source is reported once, not every cycle"

# --- (m) the project's process died -----------------------------------------

new_home gone
observe arm app --source "file:$LOG" >/dev/null
sleep 0.1 &
DEAD=$!
wait "$DEAD" 2>/dev/null || true
# Record a pid that is certainly dead: the app stopped.
sed -i.bak "s/^pids=.*/pids=$DEAD/" "$HOME_DIR/state/observe-app/session"

out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(m) a stopped project must wake once: got '$out'"
assert_contains "$out" "process stopped" "(m) the wake must say the project's process stopped"
out=$(check app)
[ -z "$out" ] || fail "(m) a stopped project must not re-wake every cycle: got '$out'"
pass "poll: a stopped project is reported once, then stays quiet"

# --- (n) silence where output was expected ----------------------------------

new_home silence
observe arm app --source "file:$LOG" --silence 1 >/dev/null
sleep 2
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(n) expected-but-absent output must wake once: got '$out'"
assert_contains "$out" "no log output" "(n) the wake must name silence as the finding"
out=$(check app)
[ -z "$out" ] || fail "(n) silence must not re-wake every cycle: got '$out'"
pass "poll: silence past the threshold is reported once"

# --- (o) stop ---------------------------------------------------------------

new_home stop
observe arm app --source "file:$LOG" >/dev/null
mkdir -p "$HOME_DIR/data/observe-app"
printf '# findings\n' > "$HOME_DIR/data/observe-app/journal.md"

out=$(observe stop app)
assert_contains "$out" "no longer observed" "(o) stop must confirm observation ended"
assert_absent "$HOME_DIR/state/observe-app.check.sh" "(o) stop must remove the check shim"
assert_absent "$HOME_DIR/state/observe-app" "(o) stop must remove the session state"
assert_present "$HOME_DIR/data/observe-app/journal.md" "(o) stop must keep the findings journal"
pass "stop: disarms the watcher poll and keeps the findings journal"
