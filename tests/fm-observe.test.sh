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
#            (m) every recorded pid dead-> reported once, with the FINAL window
#            (n) silence past --silence -> reported once
#   stop     (o) removes the shim and session state, keeps the findings journal
#
# Regressions (each was a real bug; the assertion is the fix's only guard):
#   arm      (p) a value-taking flag with no value DIES; `shift 2` past the end shifts
#                nothing and rc=1, which spun the option loop forever - a hang in the
#                one component whose invariant is that it never blocks supervision
#            (q) no discoverable pid warns, rather than silently disabling stop detection
#   poll     (r) an empty cmd: window keeps the cursor (a transient empty response must
#                not replay - and re-fire - every anomaly already consumed)
#            (s) a cmd: source that was unreachable AT ARM still starts at the end of the
#                log once it comes back, instead of flooding the first poll with history
#            (t) --ignore'd traffic proves liveness, so it cannot trip a false silence wake
#   cadence  (u) arm writes the watcher cadence knob, stop RESTORES the fleet default
#                (an observation session must not leave every check permanently sped up)
#            (w) stop RECONCILES the knob even when the session dir is already gone, so a
#                stale knob can never strand the whole fleet on the fast cadence
#   arm      (v) --from-start clears a stale needs-prime marker, so an explicitly requested
#                replay is never swallowed as a baseline
#   supervision
#            (x) an armed session is supervised work: the guards and the session-start
#                digest count it, so it survives a restart instead of dying silently
#   poll     (y) an anomaly BETWEEN repeated identical lines still surfaces. The cmd: cursor
#                anchored on the LAST occurrence of a short fingerprint, so in a log with
#                repeats - the common case, and what `--ignore heartbeat` exists for - it
#                matched too late and silently discarded everything before it. The observer
#                went quiet on the very event it exists to catch.
#            (z) a RECURRING identical finding wakes once and is then absorbed, while a new
#                or changed one always wakes. Without this, a project stuck in an error loop
#                costs a full firstmate turn every cadence period, indefinitely.
#           (aa) a confirmed-gone process RELEASES the session: no shim, no fleet cadence,
#                no supervision claim - but the session record and journal survive for a
#                re-arm. It could otherwise never fire again and still hold the whole fleet
#                on the fast cadence and demand a live watcher, forever.
#           (bb) the matched payload is capped like the window, so an incident that matches
#                on nearly every line cannot blow up the wake that matters most
#           (cc) a project name that would escape state/ is refused before any path is built
#           (dd) suppression survives an incident whose matched SET varies from sweep to
#                sweep, and one that shrinks back to an already-reported subset. Hashing the
#                whole set defeated both: the hash changed every sweep, so the error loop it
#                was built to absorb woke firstmate every single sweep.
#           (ee) a cmd: window LARGER than the cursor keep re-emitted its entire contents on
#                every poll - a permanent duplicate storm - because the stored cursor tail
#                sat in the middle of the new window and no overlap could ever be found
#           (ff) the per-check stamp the watcher actually writes is the one arm and stop
#                remove, even for a project name containing a dot, and two permitted names
#                can never collapse onto one stamp
#           (gg) ONE key rule for every matched line, collapsing only volatile noise. Keying an
#                --event line verbatim and an anomaly normalized broke both ways: the flagship
#                line matches BOTH regexes, so a crashloop kept its timestamp and order id and
#                woke every sweep, while collapsing every digit made "opened position 1 of 2 max"
#                and "opened position 3 of 2 max" one finding - so the benign event absorbed the
#                constraint breach /observe exists to catch
#           (hh) only the matched lines that RIDE in the capped payload are recorded as
#                reported, and firstmate is never woken for a line the payload does not carry:
#                a line truncated out of the evidence was marked seen, so a later sweep carrying
#                only that line was absorbed and firstmate never saw it at all
#           (ii) --max-lines 0 is refused: it would write a payload with no evidence in it and
#                record an empty key, so every sweep would wake firstmate with nothing to read
#           (ll) nothing CONSUMES a finding before its wake is out: a poll killed at the wake
#                re-reads and re-reports the same one-shot line. Committing the cursor at read
#                time destroyed it outright, and no ledger could bring back lines that are gone
#           (mm) a stop is confirmed over a grace window, never on one poll. A process manager's
#                restart gap looks exactly like a death, and convicting on it released the
#                session - shim, cadence and supervision claim, irreversibly - on a live project
#           (nn) the pattern is validated as the poll COMPILES it, not one flag at a time. The
#                poll combines them, so `--anomaly 'error|' --event 'order'` - each valid alone -
#                armed a session whose combined expression a strict grep cannot compile: the
#                counts stayed non-zero while the matched set was empty, so firstmate woke every
#                cadence period with no evidence and nothing to suppress, forever
#           (oo) a teardown interrupted part-way is FINISHED by the next poll. Marking the
#                session gone before releasing it left one that was armed but permanently
#                silent - the shim, the fleet's fast cadence and the guards' demand for a live
#                watcher all outliving the project, with every later poll exiting on the marker
#           (pp) a file: window past the byte cap is clipped on WHOLE LINES, as a cmd: window
#                already was. Clipping on an arbitrary byte opened the window mid-line, and that
#                fragment was triaged like a real line: it could match the anomaly pattern on a
#                truncation artifact alone, and it entered the suppression ledger under a key no
#                later full copy of the same line could ever match
#           (qq) a shim whose session dir vanished out-of-band SELF-CLEANS. Exiting silently left
#                the watcher calling a permanently dead check every sweep and the whole fleet on
#                a fast cadence no `status` could name and no `stop` was ever run to reconcile
#   list     (rr) a node-based tool is judged by the SCRIPT it runs, not by argv[0]. gh-axi and
#                its siblings are `#!/usr/bin/env node` scripts, so the kernel puts `node` in
#                argv[0] - an app runner the filter must not ignore - and every node-based entry
#                in the ignore list was unmatchable: `gh-axi pr list` inside a clone read as that
#                project RUNNING, and arming on it pinned a pid that vanished seconds later, so
#                the poll declared a false stop and released the session for a project never up
#   arm      (ss) --all pins what the filter hid, and the rule is RECORDED: arm and the poll must
#                answer "is this project running" the same way, or a poll re-discovering under a
#                stricter rule than arm used convicts a live project of having stopped. And a
#                session that pinned NO pid is loudly degraded (q) rather than quietly blind -
#                a watchdog that has stopped watching must never be silent about it
#   poll     (tt) the same whole-line rule at the TAIL of a file: window, where (pp) fixed only the
#                head. A block-buffered writer leaves the file mid-line in the STEADY state, so
#                consuming to the end split a line on essentially every poll and neither half
#                matched anything: "position 3 o" then "f 2 - LIMIT BREACHED" - the breach woke
#                nobody. The fragment is held for the next poll, EXCEPT on the stop read, where no
#                writer is left to finish the line and it is the traceback explaining the death
#   list     (uu) discovery never discovers ITSELF. Its own subshells inherit the invoking cwd, so
#                run from inside a clone they read as that project's processes. --all turns off the
#                argv[0] filter that had been masking them, so `arm --all` pinned three subshells
#                that were dead a second later and, the pid list being non-empty, skipped the
#                no-pids banner: stop detection reported as ON, and a false stop on the first poll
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

# A stop is only declared after the project has been missing for FM_OBSERVE_MISSING_GRACE
# seconds, so a process manager's restart gap is never mistaken for a death. The cases below
# are about what a CONFIRMED stop does, so they confirm on the first missing poll; (mm) owns
# the grace window itself and sets its own value.
export FM_OBSERVE_MISSING_GRACE=0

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

  # (rr) Most of that toolbelt - gh-axi, tasks-axi, lavish-axi, chrome-devtools-axi - is a
  # `#!/usr/bin/env node` script, and the kernel puts the INTERPRETER in argv[0]: the process
  # reads as `node /path/to/gh-axi`. An argv[0]-only filter therefore never matched any of them
  # (`node` is deliberately an app runner), so `gh-axi pr list` run inside a clone reported that
  # project as RUNNING. Arming on it pinned a pid that was gone seconds later, and the poll then
  # declared a false stop and irreversibly released the session for a project that was never up.
  HOLD="$HOME_DIR/hold.fifo"
  mkfifo "$HOLD"
  # Blocks on opening the fifo, so the process stays alive with the argv we gave it and spawns
  # no child of its own to muddy discovery.
  printf '#!/usr/bin/env bash\nread -r _ < %s\n' "$HOLD" > "$HOME_DIR/gh-axi"
  cp "$HOME_DIR/gh-axi" "$HOME_DIR/server.js"
  chmod +x "$HOME_DIR/gh-axi" "$HOME_DIR/server.js"

  ( cd "$HOME_DIR/projects/idle" && exec -a node bash "$HOME_DIR/gh-axi" ) &
  NODE_TOOL_PID=$!
  sleep 0.3
  out=$(observe list)
  kill "$NODE_TOOL_PID" 2>/dev/null || true
  wait "$NODE_TOOL_PID" 2>/dev/null || true

  idle_row=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "idle"')
  assert_contains "$idle_row" "no" \
    "(rr) a node-based toolbelt CLI (argv[0] is 'node') in a clone must not read as a running project"
  pass "list: a node-based firstmate tool is recognised by its script, not by argv[0]"

  # The other half of that rule, and the reason it is safe: an app genuinely run BY node is
  # exactly the evidence being looked for, and must still read as running.
  ( cd "$HOME_DIR/projects/app" && exec -a node bash "$HOME_DIR/server.js" ) &
  NODE_APP_PID=$!
  sleep 0.3
  out=$(observe list)
  kill "$NODE_APP_PID" 2>/dev/null || true
  wait "$NODE_APP_PID" 2>/dev/null || true
  rm -f "$HOLD"

  app_row=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "app"')
  assert_contains "$app_row" "yes" \
    "(rr) a genuine 'node server.js' must still read as running - the script is what is judged"
  assert_contains "$app_row" "$NODE_APP_PID" "(rr) the node app's pid must be reported"
  pass "list: a genuine node app still reads as running, so the interpreter rule cannot blind discovery"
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

# What the project wrote as it died is the most valuable evidence there is - the wake
# that reports the death must carry it, not just the fact of the death.
printf 'INFO placing order\nERROR Traceback: division by zero in strategy.py:42\n' >> "$LOG"
# Record a pid that is certainly dead: the app stopped.
sed -i.bak "s/^pids=.*/pids=$DEAD/" "$HOME_DIR/state/observe-app/session"

out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(m) a stopped project must wake once: got '$out'"
assert_contains "$out" "process stopped" "(m) the wake must say the project's process stopped"
assert_contains "$out" "final log window" "(m) the stop wake must carry the final log window"

payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_present "$HOME_DIR/$payload" "(m) the stop wake must point at a payload that exists"
assert_grep "division by zero" "$HOME_DIR/$payload" "(m) the dying project's traceback must reach the stop payload"

out=$(check app)
[ -z "$out" ] || fail "(m) a stopped project must not re-wake every cycle: got '$out'"
pass "poll: a stopped project is reported once, with the final log window that explains it"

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

# --- (p) a flag with no value must die, not hang ----------------------------
#
# `shift 2` with one argument left shifts NOTHING and returns 1, so an unguarded option
# loop re-reads the same flag forever. A hang here is not a cosmetic bug: it burns CPU
# inside the watcher's own check path, in the one component that must never block
# supervision. The timeout is the assertion - a regression makes this test hang, so it
# must fail loudly instead.
new_home flags
if command -v timeout >/dev/null 2>&1; then
  for flag in --source --anomaly --event --ignore --silence --cadence --max-lines; do
    rc=0
    FM_HOME="$HOME_DIR" timeout 5 "$OBSERVE" arm app --source "file:$LOG" "$flag" >/dev/null 2>&1 || rc=$?
    [ "$rc" = "124" ] && fail "(p) arm hung on a trailing $flag with no value (the shift-2 spin)"
    [ "$rc" = "0" ] && fail "(p) arm must refuse a trailing $flag with no value"
  done
  pass "arm: a value-taking flag with no value dies with an error instead of spinning forever"
else
  pass "arm: trailing-flag guard skipped (no timeout on this host)"
fi

# A bad cadence is refused rather than written into the fleet-wide watcher knob.
observe arm app --source "file:$LOG" --cadence abc >/dev/null 2>&1 \
  && fail "(p) arm must refuse a non-numeric --cadence"
observe arm app --source "file:$LOG" --cadence 0 >/dev/null 2>&1 \
  && fail "(p) arm must refuse a zero --cadence"

# --- (q) no discoverable pid must be LOUD, and stay visible ------------------
#
# any_pid_alive treats "no recorded pids" as "liveness is not our signal", which silently
# disables process-stop detection. That is reachable in normal use (a wrapper script, a
# container, a host with neither /proc nor lsof), so arm must say so rather than let the
# captain believe a finding kind is armed when it is not. A watchdog that quietly stops
# watching is the exact failure /observe exists to prevent, so the warning is a banner and
# NOT a one-off: arm's output scrolls away while the session lives on, so `status` carries
# the degraded state for the session's whole life too.
new_home nopids
err=$(FM_HOME="$HOME_DIR" "$OBSERVE" arm idle --source "file:$LOG" 2>&1 >/dev/null)
assert_contains "$err" "process stop cannot be detected" \
  "(q) arming a project with no live process must warn that a stop cannot be detected"
assert_contains "$err" "PROCESS-STOP DETECTION IS DISABLED" \
  "(q) the warning must state plainly that stop detection is disabled, not bury it in prose"
assert_contains "$err" "--all" \
  "(q) the warning must name --all as the remedy when the filter may have hidden the process"
grep -qx 'pids=' "$HOME_DIR/state/observe-idle/session" \
  || fail "(q) the session must record that it found no pids"
out=$(observe status idle)
assert_contains "$out" "stop-detection=DISABLED" \
  "(q) the degraded state must survive in status, not only in the transient arm output"
pass "arm: a session with no pinned pid is loudly degraded, in arm AND in status"

# --- (ss) --all: the escape hatch, and the SAME rule at arm and at poll -------
#
# Discovery is a filter, so it can hide a project that IS running - an entrypoint whose argv[0]
# reads as a shell or an agent tool. `list --all` could always see past it; `arm` could not, so
# such a project could only ever be armed with stop detection off, with no supported way to turn
# it on. The rule --all selects is RECORDED in the session, because arm and the poll must answer
# "is this project running" identically: a poll re-discovering under a stricter rule than arm
# pinned with would find nothing and convict a live project of having stopped.
if [ -d /proc ] || command -v lsof >/dev/null 2>&1; then
  new_home allflag
  ( cd "$HOME_DIR/projects/app" && exec -a treehouse sleep 30 ) &
  FILTERED_PID=$!
  sleep 0.3

  observe arm app --source "file:$LOG" >/dev/null
  grep -qx 'pids=' "$HOME_DIR/state/observe-app/session" \
    || fail "(ss) without --all the filtered process must stay hidden - that is the case --all exists for"

  observe arm app --all --source "file:$LOG" >/dev/null
  grep -qx "pids=$FILTERED_PID" "$HOME_DIR/state/observe-app/session" \
    || fail "(ss) --all must pin the pid the filter hid, got: $(grep '^pids=' "$HOME_DIR/state/observe-app/session")"
  grep -qx 'all=1' "$HOME_DIR/state/observe-app/session" \
    || fail "(ss) --all must be RECORDED, so the poll can re-discover under the same rule arm used"
  out=$(observe status app)
  assert_contains "$out" "stop-detection=on" "(ss) a session that pinned a pid must report stop detection as on"

  # The threading proof. The recorded pid is replaced with a dead one while the filtered process
  # is still very much alive - the shape a process-manager restart leaves behind. The poll must
  # re-discover it with the filter OFF, adopt it, and stay silent.
  sleep 0.1 &
  DEAD=$!
  wait "$DEAD" 2>/dev/null || true
  sed -i.bak "s/^pids=.*/pids=$DEAD/" "$HOME_DIR/state/observe-app/session"
  out=$(check app)
  [ -z "$out" ] || fail "(ss) a session armed with --all must re-discover with --all, but it woke: $out"
  grep -qx "pids=$FILTERED_PID" "$HOME_DIR/state/observe-app/session" \
    || fail "(ss) the poll must adopt the rediscovered pid under the session's own recorded rule"

  # Negative control: the identical dead-pid state on a session armed WITHOUT --all really does
  # convict, so the silence above is the recorded rule at work and not an artifact of this fixture.
  observe arm app --source "file:$LOG" >/dev/null 2>&1
  sed -i.bak "s/^pids=.*/pids=$DEAD/" "$HOME_DIR/state/observe-app/session"
  out=$(check app)
  assert_contains "$out" "process stopped" \
    "(ss) without the recorded --all rule the same live-but-filtered project reads as stopped"

  kill "$FILTERED_PID" 2>/dev/null || true
  wait "$FILTERED_PID" 2>/dev/null || true
  pass "arm: --all pins a filtered process, and the poll re-discovers under that very same rule"
else
  pass "arm: --all threading skipped (no /proc and no lsof on this host)"
fi

# --- (r) an empty cmd: window must not wipe the cursor ------------------------
#
# An HTTP log endpoint returning an empty array, or a rotated buffer, is a transient empty
# window - it is NOT evidence that the log was consumed. Wiping the cursor on it makes the
# next window read as entirely new and re-fires every anomaly already reported and acted
# on, which can dispatch a duplicate crewmate.
new_home emptywindow
WINDOW="$HOME_DIR/window.txt"
TOGGLE="$HOME_DIR/empty"
printf 'INFO a\nINFO b\nERROR boom\n' > "$WINDOW"
observe arm app --source "cmd:if [ -e $TOGGLE ]; then :; else cat $WINDOW; fi" >/dev/null

out=$(check app)
[ -z "$out" ] || fail "(r) arming must start at the end of the cmd: window: got '$out'"

: > "$TOGGLE"
out=$(check app)
[ -z "$out" ] || fail "(r) an empty window must be silent, not a finding: got '$out'"

rm -f "$TOGGLE"
out=$(check app)
[ -z "$out" ] || fail "(r) a transient empty window must not replay already-consumed lines: got '$out'"
pass "poll: a transient empty cmd: window keeps the cursor and never replays consumed lines"

# --- (s) a cmd: source unreachable at arm must still start at the end --------
#
# prime_cursor cannot read the end of a log it cannot reach. Leaving the cursor empty
# would mean "nothing seen yet", so the first successful poll would flood firstmate with
# the project's whole history - silently defeating the documented arm-at-the-end guarantee.
new_home unprimed
WINDOW="$HOME_DIR/window.txt"
GATE="$HOME_DIR/up"
printf 'INFO history 1\nERROR old failure nobody asked about\nINFO history 3\n' > "$WINDOW"
observe arm app --source "cmd:if [ -e $GATE ]; then cat $WINDOW; else exit 7; fi" >/dev/null

out=$(check app)
assert_contains "$out" "unreachable" "(s) a source that is down must be reported while it is down"

: > "$GATE"
out=$(check app)
[ -z "$out" ] || fail "(s) the first readable window after arming must be the baseline, not a history flood: got '$out'"

printf 'ERROR fresh failure\n' >> "$WINDOW"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(s) a genuinely new line after baselining must wake once: got '$out'"
assert_contains "$out" "1 anomalies in 1 new log lines" "(s) only the line written after baselining is new"
pass "poll: a source unreachable at arm baselines on its first real window instead of replaying history"

# --- (t) --ignore'd traffic must not trip a false silence wake ---------------
#
# A project emitting only heartbeats is ALIVE and producing output. Judging silence from
# the post-ignore set would wake firstmate with "no log output", which is simply false -
# and `--ignore heartbeat --silence <n>` is exactly the pairing the skill recommends.
new_home ignoresilence
observe arm app --source "file:$LOG" --ignore 'heartbeat' --silence 2 >/dev/null

sleep 1
printf 'DEBUG heartbeat ok\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(t) an ignored line must stay silent: got '$out'"

sleep 1.5
printf 'DEBUG heartbeat ok\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(t) a project emitting only ignored traffic is alive and must not read as silent: got '$out'"

# ...but a project that goes genuinely quiet past the threshold still surfaces.
sleep 2.5
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(t) real silence must still wake once: got '$out'"
assert_contains "$out" "no log output" "(t) genuine silence must still be reported"
pass "poll: ignored traffic proves liveness, and only genuine silence wakes firstmate"

# --- (u) the watcher cadence is armed with the session and released on stop ---
#
# The watcher only CALLS a check every FM_CHECK_INTERVAL, so the watcher's cadence IS the
# observation cadence. It is fleet-global, so an armed session speeds up every check in
# the fleet - which is acceptable only because stop gives it back.
new_home cadence
CADENCE_ENV="$HOME_DIR/config/observe.env"
assert_absent "$CADENCE_ENV" "(u) an unarmed home must carry no cadence knob"

observe arm app --source "file:$LOG" >/dev/null
assert_present "$CADENCE_ENV" "(u) arm must write the watcher cadence knob"
assert_grep "FM_CHECK_INTERVAL=30" "$CADENCE_ENV" "(u) the default armed cadence must be 30s, not the fleet's 300s"

observe arm idle --source "file:$LOG" --cadence 15 >/dev/null
assert_grep "FM_CHECK_INTERVAL=15" "$CADENCE_ENV" "(u) the fastest armed session must set the cadence"

observe stop idle >/dev/null
assert_grep "FM_CHECK_INTERVAL=30" "$CADENCE_ENV" \
  "(u) stopping one session must fall back to the cadence the remaining session still needs"

out=$(observe stop app)
assert_absent "$CADENCE_ENV" "(u) stopping the last session must RESTORE the fleet's default cadence"
assert_contains "$out" "default watcher cadence is restored" "(u) stop must say the cadence was released"
pass "cadence: armed with the session, fastest session wins, and released back to the fleet on stop"

# The watcher must actually honor the knob, or none of the above buys any responsiveness.
# The watcher's source guard lets its functions be loaded without starting the loop.
watch_interval() {  # -> the cadence fm-watch.sh would sweep at in this home
  FM_HOME="$HOME_DIR" bash -c '. "$1"; check_interval' _ "$ROOT/bin/fm-watch.sh" 2>/dev/null | tail -n 1
}

new_home cadencewatch
[ "$(watch_interval)" = "300" ] || fail "(u) an unobserved home must keep the fleet's default 300s cadence"
observe arm app --source "file:$LOG" --cadence 20 >/dev/null
[ "$(watch_interval)" = "20" ] || fail "(u) fm-watch.sh must sweep at the armed cadence, got '$(watch_interval)'"
observe stop app >/dev/null
[ "$(watch_interval)" = "300" ] || fail "(u) fm-watch.sh must return to the default cadence once disarmed, got '$(watch_interval)'"
pass "cadence: the watcher sweeps at the armed cadence and returns to the fleet default on stop"

# --- (v) --from-start must clear a stale needs-prime marker -------------------
#
# prime_cursor leaves needs-prime behind when a cmd: source was unreachable at arm. It is
# the one marker a re-arm can inherit, and a stale one makes read_cmd_source swallow the
# next real window as a baseline - silently eating the very replay --from-start exists for.
new_home fromstart
WINDOW="$HOME_DIR/window.txt"
GATE="$HOME_DIR/up"
printf 'INFO history 1\nERROR the failure to replay\n' > "$WINDOW"
SRC="cmd:if [ -e $GATE ]; then cat $WINDOW; else exit 7; fi"

observe arm app --source "$SRC" >/dev/null
assert_present "$HOME_DIR/state/observe-app/needs-prime" \
  "(v) a cmd: source unreachable at arm must defer priming"

: > "$GATE"
observe arm app --source "$SRC" --from-start >/dev/null
assert_absent "$HOME_DIR/state/observe-app/needs-prime" \
  "(v) --from-start must clear an inherited needs-prime marker"

out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(v) --from-start must replay the existing window, not baseline it: got '$out'"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep "the failure to replay" "$HOME_DIR/$payload" \
  "(v) the replayed window must carry the history the captain asked to see"
pass "arm: --from-start replays the log instead of inheriting a stale baseline marker"

# --- (w) stop must reconcile a stranded cadence knob --------------------------
#
# The knob lives in config/ (durable); the session it is derived from lives in state/
# (volatile). A session dir removed outside stop would otherwise keep the WHOLE fleet -
# merge polls included - on the fast cadence with no supported command to release it.
new_home stranded
CADENCE_ENV="$HOME_DIR/config/observe.env"
observe arm app --source "file:$LOG" >/dev/null
assert_present "$CADENCE_ENV" "(w) arm must write the cadence knob"

rm -rf "$HOME_DIR/state/observe-app" "$HOME_DIR/state/observe-app.check.sh"
observe stop app >/dev/null 2>&1 && fail "(w) stop must still report that no session is armed for the project"
assert_absent "$CADENCE_ENV" \
  "(w) stop must release a cadence knob stranded by a session dir that vanished outside stop"
pass "stop: reconciles the fleet cadence even when the session state is already gone"

# --- (x) an armed session is supervised work ---------------------------------
#
# An armed session writes no state/<id>.meta. If the guards counted only metas, then after
# a restart with an empty fleet the session would be invisible: the watcher would never be
# re-armed, observation would silently stop firing, and config/observe.env would keep every
# check in the fleet sped up for observation that is no longer happening.
new_home supervised
sup_status() {  # -> "<in-flight> <observing> <supervised>"
  bash -c '. "$1"; fm_supervision_status "$2" 300; printf "%s %s %s\n" "$FM_SUP_IN_FLIGHT" "$FM_SUP_OBSERVING" "$FM_SUP_SUPERVISED"' \
    _ "$ROOT/bin/fm-supervision-lib.sh" "$HOME_DIR/state"
}
[ "$(sup_status)" = "0 0 0" ] || fail "(x) an empty home must have no supervised work, got '$(sup_status)'"

observe arm app --source "file:$LOG" >/dev/null
[ "$(sup_status)" = "0 1 1" ] || fail "(x) an armed session must count as supervised work, got '$(sup_status)'"

# The pull guard must now alarm on a dead watcher even with an empty fleet: the observed
# project's log sample only ever runs from the watcher's check sweep.
guard_out=$(FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$HOME_DIR" "$ROOT/bin/fm-guard.sh" 2>&1)
assert_contains "$guard_out" "WATCHER DOWN" \
  "(x) the guard must alarm on a missing watcher while a project is observed, even with no tasks in flight"
assert_contains "$guard_out" "observed project(s) armed" \
  "(x) the guard banner must say observation is what is riding on the absent watcher"

# ...and the emitted supervision block must name the armed session, the way it names X mode.
block=$(FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$HOME_DIR" "$ROOT/bin/fm-supervision-instructions.sh" --harness claude 2>/dev/null)
assert_contains "$block" "Observation: 1 project(s) armed" \
  "(x) the supervision block must report the armed observation session"

observe stop app >/dev/null
[ "$(sup_status)" = "0 0 0" ] || fail "(x) stopping the session must end its supervision claim, got '$(sup_status)'"
guard_out=$(FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$HOME_DIR" "$ROOT/bin/fm-guard.sh" 2>&1)
assert_not_contains "$guard_out" "WATCHER DOWN" \
  "(x) a home with nothing armed and nothing in flight must not demand a watcher"
pass "supervision: an armed session is work that requires a live watcher, and stopping it releases that claim"

# The banner must not open with "0 task(s) in flight" when an observation session is the
# only thing riding on the absent watcher - a self-contradicting alarm.
new_home banner
observe arm app --source "file:$LOG" >/dev/null
guard_out=$(FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$HOME_DIR" "$ROOT/bin/fm-guard.sh" 2>&1)
assert_contains "$guard_out" "WATCHER DOWN" "(x) the guard must still alarm with a session armed"
assert_not_contains "$guard_out" "0 task(s) in flight" \
  "(x) the banner must not claim 0 tasks in flight when observation is what needs the watcher"
assert_contains "$guard_out" "supervised work" \
  "(x) the banner must lead with the supervised work that is actually riding on the watcher"
pass "supervision: the watcher-down banner names supervised work, not '0 task(s) in flight'"

# --- (y) an anomaly between repeated identical lines must never be dropped ----
#
# THE bug this whole cursor exists to not have. The cmd: cursor was the last 3 lines, and it
# scanned the new window BACKWARDS for them - anchoring on their LAST occurrence. A log full
# of repeats (heartbeats: the very thing --ignore is for) matches that fingerprint in several
# places, so everything between the true cursor and the trailing match was silently thrown
# away. An ERROR sitting between two heartbeat blocks was never emitted, never triaged, never
# woken on: the observer went quiet on exactly the event it exists to catch.
new_home cursorrepeats
WINDOW="$HOME_DIR/window.txt"
printf 'DEBUG heartbeat ok\nDEBUG heartbeat ok\nDEBUG heartbeat ok\n' > "$WINDOW"
observe arm app --source "cmd:cat $WINDOW" --ignore 'heartbeat' >/dev/null

out=$(check app)
[ -z "$out" ] || fail "(y) an unchanged window of repeats must stay silent: got '$out'"

# The window now carries an anomaly BETWEEN two identical heartbeat blocks.
printf 'DEBUG heartbeat ok\nDEBUG heartbeat ok\nDEBUG heartbeat ok\nERROR boom\nDEBUG heartbeat ok\nDEBUG heartbeat ok\nDEBUG heartbeat ok\n' > "$WINDOW"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(y) an anomaly between repeated identical lines MUST wake: got '$out'"
assert_contains "$out" "1 anomalies" "(y) the anomaly hidden between repeats must be counted"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep "ERROR boom" "$HOME_DIR/$payload" \
  "(y) the anomaly between two identical heartbeat blocks must reach the payload"

out=$(check app)
[ -z "$out" ] || fail "(y) the consumed window must not re-wake: got '$out'"
pass "poll: an anomaly between repeated identical log lines is never dropped by the cursor"

# --- (z) a recurring identical finding wakes once, a changed one always wakes --
#
# A project stuck in an error loop emits a fresh matching line every sweep. Reporting it
# every sweep costs a full firstmate turn per cadence period, indefinitely - and does so in
# precisely the situation where firstmate has already dispatched or escalated. The skill
# promises "dispatch once, then absorb the repeats until it lands"; this is what makes that
# promise mechanical rather than a hope.
new_home repeat
observe arm app --source "file:$LOG" >/dev/null

printf '2026-07-13T10:00:01 ERROR db timeout, order 8821 abandoned\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(z) a first occurrence must ALWAYS wake: got '$out'"

# The same problem, one sweep later: a new timestamp and a new order id, the same finding.
printf '2026-07-13T10:00:31 ERROR db timeout, order 8822 abandoned\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(z) the same recurring finding must be absorbed, not re-woken: got '$out'"

# A genuinely different anomaly is never suppressed, whatever is already recurring.
printf 'ERROR disk full\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(z) a NEW anomaly must always wake, even during a recurring one: got '$out'"
assert_contains "$out" "1 anomalies" "(z) the new anomaly must be the finding"

# Suppression is bounded: an incident that is still burning re-surfaces on its own.
new_home cooldown
export FM_OBSERVE_REPEAT_COOLDOWN=1
observe arm app --source "file:$LOG" >/dev/null
printf 'ERROR still burning\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(z) the first occurrence must wake: got '$out'"
printf 'ERROR still burning\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(z) an immediate repeat must be absorbed: got '$out'"
sleep 2
printf 'ERROR still burning\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(z) a still-recurring finding must re-surface once its cooldown elapses: got '$out'"
unset FM_OBSERVE_REPEAT_COOLDOWN
pass "poll: a recurring finding wakes once and is then absorbed until it changes or its cooldown elapses"

# --- (aa) a gone process releases the session --------------------------------
#
# Once the observed process is confirmed gone the log is frozen, so the shim can never fire
# again. Leaving the session armed kept the WHOLE fleet on the fast check cadence and kept
# the guards demanding a live watcher for a session that was already over - forever, unless
# firstmate remembered to run stop by hand. The record must survive, though: the captain
# re-arms from it after a restart.
new_home release
CADENCE_ENV="$HOME_DIR/config/observe.env"
mkdir -p "$HOME_DIR/data/observe-app"
printf '# findings\n' > "$HOME_DIR/data/observe-app/journal.md"
observe arm app --source "file:$LOG" >/dev/null
assert_present "$CADENCE_ENV" "(aa) arm must write the cadence knob"

sleep 0.1 &
DEAD=$!
wait "$DEAD" 2>/dev/null || true
printf 'ERROR Traceback: the death\n' >> "$LOG"
sed -i.bak "s/^pids=.*/pids=$DEAD/" "$HOME_DIR/state/observe-app/session"

out=$(check app)
assert_contains "$out" "process stopped" "(aa) the stop must still be reported once, with its final window"

assert_absent "$HOME_DIR/state/observe-app.check.sh" \
  "(aa) a session that can never fire again must not stay armed in the watcher's sweep"
assert_absent "$CADENCE_ENV" \
  "(aa) a dead session must give the fleet its default check cadence back, without waiting for a manual stop"
assert_present "$HOME_DIR/state/observe-app/session" "(aa) the session record must survive for a re-arm"
assert_present "$HOME_DIR/data/observe-app/journal.md" "(aa) the findings journal must survive"

sup_status() {  # -> "<in-flight> <observing> <supervised>"
  bash -c '. "$1"; fm_supervision_status "$2" 300; printf "%s %s %s\n" "$FM_SUP_IN_FLIGHT" "$FM_SUP_OBSERVING" "$FM_SUP_SUPERVISED"' \
    _ "$ROOT/bin/fm-supervision-lib.sh" "$HOME_DIR/state"
}
[ "$(sup_status)" = "0 0 0" ] || fail "(aa) a released session must drop its supervision claim, got '$(sup_status)'"
guard_out=$(FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$HOME_DIR" "$ROOT/bin/fm-guard.sh" 2>&1)
assert_not_contains "$guard_out" "WATCHER DOWN" \
  "(aa) a released session must not keep demanding a live watcher it can never use"

out=$(observe status app)
assert_contains "$out" "released" "(aa) status must say the session was released, so firstmate knows to re-arm"

# Re-arming after the project restarts is one command, and it takes back everything it gave up.
observe arm app --source "file:$LOG" >/dev/null
assert_present "$HOME_DIR/state/observe-app.check.sh" "(aa) a re-arm must arm the poll shim again"
assert_present "$CADENCE_ENV" "(aa) a re-arm must take the fast cadence back"
[ "$(sup_status)" = "0 1 1" ] || fail "(aa) a re-armed session must count as supervised work again, got '$(sup_status)'"
pass "poll: a confirmed-gone process releases the shim, the fleet cadence and the supervision claim, keeping its record"

# --- (bb) the matched payload is capped --------------------------------------
#
# A cmd: source's window is bounded only by what the command returns, so a burst where
# nearly every line matches wrote an arbitrarily large matched section - a token blowup on
# exactly the wake that matters most.
new_home cap
observe arm app --source "file:$LOG" --max-lines 5 >/dev/null
for i in $(seq 1 40); do printf 'ERROR boom %s\n' "$i" >> "$LOG"; done
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(bb) the burst must wake with exactly one line: got '$out'"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep "truncated" "$HOME_DIR/$payload" "(bb) a truncated matched section must say so"
assert_grep "ERROR boom 40" "$HOME_DIR/$payload" "(bb) the newest matched lines must be kept"
grep -q "ERROR boom 1$" "$HOME_DIR/$payload" \
  && fail "(bb) the matched section must be capped at --max-lines, not carry the whole burst"
total=$(grep -c '' "$HOME_DIR/$payload")
[ "$total" -le 20 ] || fail "(bb) a capped payload must stay small; got $total lines"
pass "poll: the matched payload is capped like the window, so a burst cannot blow up the wake"

# --- (cc) a project name can never escape state/ ------------------------------
#
# The name is interpolated straight into the session dir, the check shim and the journal
# path - and stop does `rm -rf` on the session dir. `[ -d "$PROJECTS/$proj" ]` happily
# accepts a traversing name, so a slip could create state, and delete directories, outside
# state/. Validate before a single path is built.
new_home traversal
CANARY="$TMP_ROOT/canary"
mkdir -p "$CANARY"
for bad in "../../canary" "../projects/app" ".." "." "app/../../etc" "app;rm"; do
  observe arm "$bad" --source "file:$LOG" >/dev/null 2>&1 \
    && fail "(cc) arm must refuse the traversing/unsafe project name: $bad"
  observe stop "$bad" >/dev/null 2>&1 \
    && fail "(cc) stop must refuse the traversing/unsafe project name: $bad"
  observe status "$bad" >/dev/null 2>&1 \
    && fail "(cc) status must refuse the traversing/unsafe project name: $bad"
  observe poll "$bad" >/dev/null 2>&1 \
    && fail "(cc) poll must refuse the traversing/unsafe project name: $bad"
done
assert_present "$CANARY" "(cc) a refused name must never have reached rm -rf"
[ -z "$(find "$TMP_ROOT/traversal/state" -mindepth 1 -maxdepth 1 2>/dev/null)" ] \
  || fail "(cc) a refused name must not have created any session state"
pass "arm/poll/status/stop: a project name that would escape state/ is refused before any path is built"

# --- (dd) suppression holds when the matched set VARIES -----------------------
#
# A real error loop does not repeat one identical matched set. A primary error fires every
# sweep while a secondary flaps in and out, so the SET changes on every sweep - and a
# whole-set hash therefore changed on every sweep too, waking firstmate every cadence period
# in exactly the incident the suppression exists to absorb. The unit of identity has to be
# the LINE: nothing already reported wakes again, and anything new always does.
new_home varyingset
observe arm app --source "file:$LOG" >/dev/null

printf 'ERROR primary down at 10:00:01\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(dd) the first occurrence must wake: got '$out'"

# The secondary joins: a genuinely new anomaly, so this MUST wake.
printf 'ERROR primary down at 10:00:31\nERROR secondary flapping\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(dd) a new anomaly alongside a known one must wake: got '$out'"

# The secondary drops out again: the set SHRANK back to an already-reported subset, which is
# not a new problem.
printf 'ERROR primary down at 10:01:01\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(dd) a set that shrank back to an already-reported subset must be absorbed: got '$out'"

# ...and back, and out again, sweep after sweep: the incident is unchanged, so it stays quiet.
printf 'ERROR primary down at 10:01:31\nERROR secondary flapping\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(dd) a varying-but-known matched set must be absorbed, not woken on: got '$out'"
printf 'ERROR primary down at 10:02:01\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(dd) the flapping incident must stay absorbed: got '$out'"

# A third, genuinely new error still always gets through.
printf 'ERROR primary down at 10:02:31\nERROR disk full\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(dd) a brand new anomaly must wake even mid-incident: got '$out'"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep "ERROR disk full" "$HOME_DIR/$payload" "(dd) the new anomaly must reach the payload"
pass "poll: a recurring incident whose matched set varies (or shrinks) is absorbed, and a new anomaly always wakes"

# --- (ee) a cmd: window larger than the cursor keep ---------------------------
#
# The cursor kept only a TAIL of the previous window. A source returning a window longer than
# that tail - an HTTP /logs endpoint handing back the last 1000 entries - put the stored tail
# in the MIDDLE of the next window, where the head-anchored overlap search can never find it.
# Overlap resolved to 0 and the WHOLE window was re-emitted as new, on every single poll:
# wrong counts, oversized payloads, and repeated wakes, forever. The cursor is the whole
# window now, so the overlap resolves whatever the window's size.
new_home bigwindow
BIG="$HOME_DIR/big.log"
: > "$BIG"
for i in $(seq 1 600); do printf 'tick %s ok\n' "$i" >> "$BIG"; done
observe arm app --source "cmd:tail -n 600 $BIG" >/dev/null

out=$(check app)
[ -z "$out" ] || fail "(ee) an unchanged 600-line window must emit NOTHING: got '$out'"
out=$(check app)
[ -z "$out" ] || fail "(ee) a second identical poll of a large window must still emit nothing: got '$out'"

# The window rolls forward by one line: only that line is new.
printf 'ERROR boom\n' >> "$BIG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(ee) the one genuinely new line must wake exactly once: got '$out'"
assert_contains "$out" "in 1 new log lines" \
  "(ee) only the new line may count as new; the whole window must not be re-emitted"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep "ERROR boom" "$HOME_DIR/$payload" "(ee) the new line must reach the payload"

out=$(check app)
[ -z "$out" ] || fail "(ee) the consumed large window must not re-wake: got '$out'"

# The cursor is byte-capped like a file: read, and that clip is the one place a whole-window
# cursor could still go wrong: a partial line left at the head would never match the same
# line in the next window, so one line would re-emit forever. The clip is on whole lines.
new_home clipped
CLIP="$HOME_DIR/clip.log"
: > "$CLIP"
for i in $(seq 1 500); do printf 'tick %s padded out so the window comfortably exceeds the byte cap\n' "$i" >> "$CLIP"; done
export FM_OBSERVE_MAX_BYTES=4096
observe arm app --source "cmd:tail -n 500 $CLIP" >/dev/null

out=$(check app)
[ -z "$out" ] || fail "(ee) an unchanged window past the byte cap must emit nothing: got '$out'"
printf 'ERROR clipped boom\n' >> "$CLIP"
out=$(check app)
assert_contains "$out" "in 1 new log lines" \
  "(ee) only the new line may survive the byte clip; a partial head line must not re-emit"
out=$(check app)
[ -z "$out" ] || fail "(ee) the consumed byte-clipped window must not re-wake: got '$out'"
unset FM_OBSERVE_MAX_BYTES
pass "poll: a cmd: window larger than the cursor keep re-emits nothing, so a duplicate storm is impossible"

# --- (ff) the per-check stamp is the one the watcher actually writes -----------
#
# fm-observe.sh hand-built the watcher's cadence stamp name instead of deriving it, so for a
# project whose name carries a dot the two spellings disagreed: stop removed a path that never
# existed, the watcher's real stamp survived, and a re-armed session's first poll was delayed
# by a whole cadence period. One owner (bin/fm-check-lib.sh) derives it for both, so the stamp
# is asked of that owner here too rather than re-spelled in this test.
stamp_of() {  # <check-script path> -> the stamp bin/fm-watch.sh's sweep writes for it
  bash -c '. "$1"; fm_check_stamp "$2" "$3"' _ "$ROOT/bin/fm-check-lib.sh" "$HOME_DIR/state" "$1"
}

new_home dotted
mkdir -p "$HOME_DIR/projects/my.app"
observe arm my.app --source "file:$LOG" >/dev/null
SHIM="$HOME_DIR/state/observe-my.app.check.sh"
assert_present "$SHIM" "(ff) a dotted project name must still arm its shim"

STAMP=$(stamp_of "$SHIM")
: > "$STAMP"
observe stop my.app >/dev/null
assert_absent "$STAMP" \
  "(ff) stop must retire the cadence stamp the watcher actually writes, or a re-arm waits out a spent interval"

: > "$STAMP"
observe arm my.app --source "file:$LOG" >/dev/null
assert_absent "$STAMP" "(ff) a re-arm must clear a stale cadence stamp so its first poll is immediate"

# The same name mapped injectively: an underscored sibling of a dotted project is a name the
# system permits, and the two must never share one stamp - a shared stamp starves whichever
# check the sweep did not run for a whole interval.
mkdir -p "$HOME_DIR/projects/my_app"
observe arm my_app --source "file:$LOG" >/dev/null
[ "$(stamp_of "$HOME_DIR/state/observe-my_app.check.sh")" != "$STAMP" ] \
  || fail "(ff) observing my.app and my_app must not share one cadence stamp"
pass "arm/stop: the per-check cadence stamp is derived from one owner, so a dotted project name cannot strand it"

# --- (gg) volatile noise is absorbed, a semantic counter never is ---------------
#
# One normalization rule keys every matched line, and it collapses only VOLATILE NOISE:
# timestamps, uuids, hex blobs, and digit runs of four or more (ids, epochs, sequence numbers).
# A digit run of three or fewer is a small counter, and there the number IS the finding: a
# constraint declared as "at most 2 positions" is breached by "opened position 3 of 2 max" and
# satisfied by "opened position 1 of 2 max". Splitting the rule by KIND instead - normalizing an
# anomaly, keying an event verbatim - could not hold, because the flagship line is BOTH: an
# order-rejection crash matches the anomaly regex AND the event regex, and keyed verbatim it
# carried its timestamp and order id, so one crashloop woke firstmate every single sweep.
new_home event-digits
observe arm app --source "file:$LOG" --event 'position|order' >/dev/null

printf 'INFO opened position 1 of 2 max\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(gg) the first event must wake: got '$out'"

printf 'INFO opened position 1 of 2 max\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(gg) a repeated identical event must be absorbed: got '$out'"

printf 'INFO opened position 3 of 2 max\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(gg) the constraint breach must WAKE, not be absorbed by the benign event: got '$out'"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep "opened position 3 of 2 max" "$HOME_DIR/$payload" \
  "(gg) the breaching event line must reach the payload firstmate reads"

# The breach must survive the overlap too: a line that matches BOTH regexes is keyed by the same
# rule as any other, so its small counter is still the signal.
printf 'ERROR: opened position 1 of 2 max\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(gg) a benign anomaly+event line must wake the first time: got '$out'"
printf 'ERROR: opened position 3 of 2 max\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] \
  || fail "(gg) a breach that also matches the anomaly regex must never be absorbed by its benign sibling: got '$out'"
assert_grep "ERROR: opened position 3 of 2 max" "$HOME_DIR/$(printf '%s\n' "$out" | sed 's/.*-> //')" \
  "(gg) the breaching anomaly+event line must reach the payload"

# ...and the crashloop stays absorbed, even though that line matches both regexes too: it recurs
# with a new timestamp and a new order id, which are noise, and nothing else changes.
printf '2026-07-13T10:00:01 ERROR order 8821 rejected: insufficient margin\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(gg) the first crash must wake: got '$out'"
printf '2026-07-13T10:00:31 ERROR order 8822 rejected: insufficient margin\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(gg) a crash recurring with only a new timestamp and order id must be absorbed: got '$out'"
printf '2026-07-13T10:01:01 ERROR order 8823 rejected: insufficient margin\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(gg) the crashloop must stay absorbed sweep after sweep: got '$out'"

# The same crashloop carrying a 32-char trace id, the commonest shape of all. A hex blob routinely
# contains a run of four or more digits, so a bare-digit rule applied before the hex rule split the
# id and left fragments too short for the hex rule to collapse - the key still varied with the id,
# and the ledger never matched it. The rules run longest volatile form first for exactly this.
printf '2026-07-13T11:00:01 ERROR request f47ac10b58cc4372a5670e02b2c3d479 failed: db refused\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(gg) the first trace-id crash must wake: got '$out'"
printf '2026-07-13T11:00:31 ERROR request 9c2b7e41aa3d4f8e91d0b6c5a7e2f13d failed: db refused\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(gg) a crash recurring with only a fresh trace id must be absorbed: got '$out'"
printf '2026-07-13T11:01:01 ERROR request 3fd8a91ce70b42d5b1c9e807f6a4d2be failed: db refused\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(gg) the trace-id crashloop must stay absorbed sweep after sweep: got '$out'"
pass "poll: volatile noise is absorbed as one finding, while a differ-by-counter breach always wakes"

# --- (hh) only the lines that RIDE in the payload are recorded as reported ------
#
# The matched section is capped at --max-lines, so on a burst the oldest matched lines are
# truncated out of the evidence firstmate actually reads. Recording them as reported anyway
# claimed firstmate had been woken with a line it never saw: if that line recurred with no
# other fresh line beside it, the finding was absorbed and it was never seen at all.
new_home ledger-cap
observe arm app --source "file:$LOG" --max-lines 1 >/dev/null

printf 'ERROR first failure\nERROR second failure\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(hh) the burst must wake: got '$out'"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep "ERROR second failure" "$HOME_DIR/$payload" "(hh) the newest matched line must ride in the payload"
grep -q "^ERROR first failure$" "$HOME_DIR/$payload" \
  && fail "(hh) the capped matched section must have truncated the older line"

# The truncated line recurs alone: firstmate was never woken with it, so it must wake now.
printf 'ERROR first failure\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(hh) a matched line truncated out of the payload must not count as reported: got '$out'"
assert_grep "ERROR first failure" "$HOME_DIR/$(printf '%s\n' "$out" | sed 's/.*-> //')" \
  "(hh) the line firstmate never saw must now reach a payload"

# A line that DID ride in the payload is still absorbed on its repeat.
printf 'ERROR second failure\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(hh) a line already reported in a payload must stay absorbed: got '$out'"

# The other half of the same contract: the wake and the evidence must agree. A blind tail could
# wake firstmate FOR a line and then truncate that very line out of the payload it is told to
# read - an evidence-free wake, repeated forever, because the line was never recorded either.
# The not-yet-reported lines are kept first, so the line the wake is for is always in the payload.
new_home ledger-evidence
observe arm app --source "file:$LOG" --max-lines 1 >/dev/null

printf 'ERROR known repeat\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(hh) the first occurrence must wake: got '$out'"

# One poll, two matched lines, cap of one: the OLDER line is the new problem and the newer one is
# already reported. The wake is for the older line, so the older line is what must ride.
printf 'ERROR brand new\nERROR known repeat\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(hh) a genuinely new line must wake even when a known one is newer: got '$out'"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep "ERROR brand new" "$HOME_DIR/$payload" \
  "(hh) firstmate must never be woken for a line the capped payload does not carry"

printf 'ERROR brand new\n' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(hh) the line that rode in the payload must now be absorbed: got '$out'"
pass "poll: the wake decision, the payload evidence and the ledger are all the same set of lines"

# --- (ii) --max-lines 0 is refused --------------------------------------------
#
# A cap of zero writes a payload with an empty matched section and an empty window, records an
# empty ledger key, and still prints a wake line - so every cadence period costs a firstmate turn
# with nothing to read and no suppression that can ever bite.
new_home maxlines-zero
observe arm app --source "file:$LOG" --max-lines 0 >/dev/null 2>&1 \
  && fail "(ii) arm must refuse --max-lines 0"
assert_absent "$HOME_DIR/state/observe-app.check.sh" "(ii) a refused cap must not have armed a shim"
observe arm app --source "file:$LOG" --max-lines 1 >/dev/null \
  || fail "(ii) the smallest usable cap must still be accepted"
pass "arm: --max-lines 0 is refused, so an evidence-free wake every cadence period is impossible"

# --- (jj) a restarted project is adopted, never reported as stopped -------------
#
# A project restarted by its own process manager (pm2, systemd, a supervisor, a reloader)
# comes back under NEW pids, so every pid recorded at arm time is dead while the project is
# very much alive. Pinning the stop signal to those pids reported a stop, released the
# session's shim, cadence and supervision claim, and silently ended observation on a running
# project - the one failure the observer can never be allowed to have.
new_home restart
if [ -d /proc ] || command -v lsof >/dev/null 2>&1; then
  observe arm app --source "file:$LOG" >/dev/null

  # The arm-time process dies and the project comes back under a new pid, exactly as a
  # process manager would restart it.
  sleep 0.1 &
  OLD_PID=$!
  wait "$OLD_PID" 2>/dev/null || true
  sed -i.bak "s/^pids=.*/pids=$OLD_PID/" "$HOME_DIR/state/observe-app/session"

  ( cd "$HOME_DIR/projects/app" && exec sleep 30 ) &
  NEW_PID=$!
  sleep 0.3

  printf 'INFO restarted and trading again\n' >> "$LOG"
  out=$(check app)
  kill "$NEW_PID" 2>/dev/null || true

  assert_not_contains "$out" "process stopped" \
    "(jj) a project running under NEW pids must never be reported as stopped"
  [ -z "$out" ] || fail "(jj) benign traffic from the restarted project must stay silent: got '$out'"
  assert_present "$HOME_DIR/state/observe-app.check.sh" \
    "(jj) a restarted project must keep its poll shim: observation continues"
  assert_absent "$HOME_DIR/state/observe-app/released" \
    "(jj) a live project's session must not release itself"
  grep -qx "pids=$NEW_PID" "$HOME_DIR/state/observe-app/session" \
    || fail "(jj) the rediscovered pids must be adopted into the session record, got: $(grep '^pids=' "$HOME_DIR/state/observe-app/session")"

  # The rediscovery must not blunt the real signal: with the project genuinely gone, the stop
  # is still reported once, with its final window, and the session still releases itself.
  wait "$NEW_PID" 2>/dev/null || true
  printf 'ERROR Traceback: fatal shutdown\n' >> "$LOG"
  out=$(check app)
  [ "$(nlines "$out")" = "1" ] || fail "(jj) a genuinely stopped project must still wake once: got '$out'"
  assert_contains "$out" "process stopped" "(jj) real death must still be reported as a stop"
  assert_contains "$out" "final log window" "(jj) the stop wake must still carry the final log window"
  assert_absent "$HOME_DIR/state/observe-app.check.sh" \
    "(jj) a genuinely stopped project must still release its shim"
  pass "poll: a restarted project is adopted under its new pids, while a real stop is still reported once"
else
  pass "poll: restart adoption skipped (no /proc and no lsof on this host)"
fi

# --- (jjs) --all re-discovery is pinned to the command subject arm recorded -----
#
# --all turns off the shell/editor/agent filter, so a bare shell cwd-ed into the clone is
# discoverable under it. Without a second constraint, re-discovery would adopt that shell as the
# project the moment the real app died, and mask the death forever. Re-discovery is therefore
# pinned to the command subjects arm recorded: a respawned app (same command, new pid) is
# re-adopted, but an unrelated shell in the same cwd is never mistaken for the project.
new_home allsubject
if [ -d /proc ] || command -v lsof >/dev/null 2>&1; then
  # The real app runs under a command the filter would hide ("treehouse"), so it is pinned with
  # --all - exactly the case where the subject pin, not the ignore filter, is the only guard.
  ( cd "$HOME_DIR/projects/app" && exec -a treehouse sleep 30 ) &
  APP_PID=$!
  sleep 0.3
  observe arm app --all --source "file:$LOG" >/dev/null
  grep -qx "pids=$APP_PID" "$HOME_DIR/state/observe-app/session" \
    || fail "(jjs) --all must pin the live app, got: $(grep '^pids=' "$HOME_DIR/state/observe-app/session")"
  grep -qx 'subjects=treehouse' "$HOME_DIR/state/observe-app/session" \
    || fail "(jjs) arm must record the pinned command subject, got: $(grep '^subjects=' "$HOME_DIR/state/observe-app/session")"

  # Positive: the app is restarted under the SAME command with a NEW pid. It must be re-adopted
  # and stay silent, exactly as a process-manager restart should be.
  kill "$APP_PID" 2>/dev/null || true
  wait "$APP_PID" 2>/dev/null || true
  ( cd "$HOME_DIR/projects/app" && exec -a treehouse sleep 30 ) &
  RESPAWN_PID=$!
  sleep 0.3
  out=$(check app)
  [ -z "$out" ] || fail "(jjs) a respawned app with the same command subject must be re-adopted silently, but it woke: $out"
  grep -qx "pids=$RESPAWN_PID" "$HOME_DIR/state/observe-app/session" \
    || fail "(jjs) the respawned app must be adopted under its new pid, got: $(grep '^pids=' "$HOME_DIR/state/observe-app/session")"

  # Negative: the app dies and only an UNRELATED shell remains cwd-ed in the clone. Under --all
  # the ignore filter is off, so without the subject pin this shell would be adopted and hide the
  # death. It must NOT be adopted, and the stop must be reported once the grace window elapses.
  kill "$RESPAWN_PID" 2>/dev/null || true
  wait "$RESPAWN_PID" 2>/dev/null || true
  ( cd "$HOME_DIR/projects/app" && exec -a bash sleep 30 ) &
  SHELL_PID=$!
  sleep 0.3
  printf 'ERROR fatal: shutting down\n' >> "$LOG"
  out=$(check app)
  kill "$SHELL_PID" 2>/dev/null || true
  wait "$SHELL_PID" 2>/dev/null || true
  assert_contains "$out" "process stopped" \
    "(jjs) a bare shell in the clone must NOT be adopted under --all, so the death is still reported"
  assert_absent "$HOME_DIR/state/observe-app.check.sh" \
    "(jjs) the unmasked stop must still release the poll shim"
  pass "poll: --all re-discovery re-adopts only the pinned command subject, never a bare shell in the clone"
else
  pass "poll: --all subject-pinned re-discovery skipped (no /proc and no lsof on this host)"
fi

# --- (kk) an unusable pattern is refused at arm --------------------------------
#
# An invalid ERE makes `grep -E` exit 2 having printed nothing, and the poll wraps every grep
# in `|| true`. An invalid --ignore therefore empties the ENTIRE window, so no anomaly and no
# event can ever match again: the session is permanently blind, and run_check discards the
# stderr that would have explained it. A newline in a value is the same class of silent
# corruption - the session file is key=value LINES, so the rest of the value is dropped.
new_home badpattern
for bad_flag in --anomaly --event --ignore; do
  observe arm app --source "file:$LOG" "$bad_flag" 'ERROR(' >/dev/null 2>&1 \
    && fail "(kk) arm must refuse an uncompilable ERE passed to $bad_flag"
  assert_absent "$HOME_DIR/state/observe-app.check.sh" \
    "(kk) a refused $bad_flag pattern must not have armed a shim that can never match"
done
err=$(FM_HOME="$HOME_DIR" "$OBSERVE" arm app --source "file:$LOG" --ignore 'ERROR(' 2>&1 >/dev/null)
assert_contains "$err" "not a valid extended regular expression" \
  "(kk) the refusal must say why, rather than leaving the captain to guess"

observe arm app --source "file:$LOG" --anomaly 'ERROR
heartbeat' >/dev/null 2>&1 \
  && fail "(kk) arm must refuse a pattern carrying a newline, which the session file truncates"
observe arm app --source "file:$LOG
extra=1" >/dev/null 2>&1 \
  && fail "(kk) arm must refuse a --source carrying a newline"
assert_absent "$HOME_DIR/state/observe-app.check.sh" \
  "(kk) a refused newline value must not have armed a shim"

# A legitimate ERE with the same characters still arms, so the guard cannot be a blanket ban.
observe arm app --source "file:$LOG" --anomaly 'ERROR|(WARN .*retry)' --ignore 'heartbeat|ping' >/dev/null \
  || fail "(kk) a valid ERE must still arm"
printf 'heartbeat ok\nWARN connection retry 1\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(kk) the armed patterns must actually triage: got '$out'"
pass "arm: an uncompilable or newline-carrying pattern is refused, instead of arming a permanently blind session"

# --- (ll) nothing consumes a finding before its wake is delivered ---------------
#
# A poll can die at any moment: the watcher caps every check at FM_CHECK_TIMEOUT, and a watcher
# restart takes its check child with it. Both of the things that CONSUME a finding used to happen
# before the wake was out. The ledger was stamped first, so a killed poll marked the finding as
# already reported while firstmate was never woken and it stayed absorbed for the whole cooldown.
# Worse, the cursor was committed at READ time, so the lines were consumed from the log window
# outright: no later poll could recover them, and a ONE-SHOT finding - a single traceback that
# never recurs - was lost for good. Both now happen only after the wake line is printed, so a
# killed poll costs at most a duplicate wake.
new_home ledger-order
observe arm app --source "file:$LOG" >/dev/null
printf 'ERROR Traceback: division by zero\n' >> "$LOG"

# A reader that exits before the poll prints kills it with SIGPIPE at exactly the printf that
# delivers the wake - the poll dies with the finding undelivered.
bash "$HOME_DIR/state/observe-app.check.sh" 2>/dev/null | head -n 0 || true
if [ -s "$HOME_DIR/state/observe-app/reported-lines" ]; then
  fail "(ll) a poll that died before delivering its wake must not record the finding as reported"
fi

# Nothing more is written to the log: the ONE-SHOT traceback must come back purely because the
# killed poll never consumed it, which is the property a stamped ledger alone cannot give.
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(ll) an undelivered finding must be re-read and wake on the next poll: got '$out'"
assert_contains "$out" "1 anomalies" "(ll) the recovered wake must still name the finding"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep "division by zero" "$HOME_DIR/$payload" \
  "(ll) the recovered wake must carry the very line the killed poll failed to deliver"
assert_present "$HOME_DIR/state/observe-app/reported-lines" \
  "(ll) a delivered wake must record its lines, so the repeat is absorbed"

out=$(check app)
[ -z "$out" ] || fail "(ll) once delivered, the finding must be consumed and not re-wake: got '$out'"
pass "poll: a finding is consumed - cursor and ledger - only after its wake is actually delivered"

# --- (mm) a stop is confirmed over time, never on a single poll -----------------
#
# A process manager's restart has a GAP: systemd's RestartSec, a pm2 backoff, a reloader that
# tears down before it rebuilds. In that gap every recorded pid is dead AND discovery finds
# nothing, which is exactly what a real death looks like. Convicting on one poll therefore
# reported a stop and called release_session - which gives back the shim, the fast cadence and
# the supervision claim IRREVERSIBLY - on a project that was seconds from being back. So the
# project must stay missing for the whole grace window, and a poll that re-discovers it clears
# the suspicion silently.
new_home gonegrace
if [ -d /proc ] || command -v lsof >/dev/null 2>&1; then
  export FM_OBSERVE_MISSING_GRACE=3
  observe arm app --source "file:$LOG" >/dev/null

  sleep 0.1 &
  DEAD=$!
  wait "$DEAD" 2>/dev/null || true
  printf 'ERROR Traceback: the death\n' >> "$LOG"
  sed -i.bak "s/^pids=.*/pids=$DEAD/" "$HOME_DIR/state/observe-app/session"

  out=$(check app)
  [ -z "$out" ] || fail "(mm) a project missing for less than the grace window must say nothing: got '$out'"
  assert_present "$HOME_DIR/state/observe-app.check.sh" \
    "(mm) an unconfirmed stop must never release the poll shim"
  assert_absent "$HOME_DIR/state/observe-app/released" \
    "(mm) an unconfirmed stop must never release the session"
  assert_present "$HOME_DIR/state/observe-app/missing-since" \
    "(mm) the first missing poll must record when the project went missing, not convict on it"

  # The project comes back under a new pid, as a process manager restarts it. The suspicion is
  # dropped silently, the new pid is adopted, and observation simply carries on.
  ( cd "$HOME_DIR/projects/app" && exec sleep 30 ) &
  NEW_PID=$!
  sleep 0.3
  out=$(check app)
  kill "$NEW_PID" 2>/dev/null || true

  assert_not_contains "$out" "process stopped" \
    "(mm) a project that came back inside the grace window must never be reported as stopped"
  assert_absent "$HOME_DIR/state/observe-app/missing-since" \
    "(mm) re-discovering the project must clear the missing marker"
  assert_present "$HOME_DIR/state/observe-app.check.sh" \
    "(mm) a restarted project must keep its poll shim: observation continues"
  # The window held back during the gap was not consumed by it, so it is triaged now.
  assert_contains "$out" "1 anomalies" \
    "(mm) the window held while the project was missing must be triaged once it is back, not eaten"

  # Now the project really is gone. It stays missing past the grace window, and only THEN is the
  # stop declared: once, with the final log window, and the session releases itself.
  wait "$NEW_PID" 2>/dev/null || true
  printf 'ERROR Traceback: fatal shutdown\n' >> "$LOG"
  out=$(check app)
  [ -z "$out" ] || fail "(mm) the first poll of a real death must still wait out the grace window: got '$out'"
  sleep 4
  out=$(check app)
  [ "$(nlines "$out")" = "1" ] || fail "(mm) a project missing past the grace window must wake exactly once: got '$out'"
  assert_contains "$out" "process stopped" "(mm) a confirmed stop must be reported"
  assert_contains "$out" "final log window" "(mm) the confirmed stop must carry the final log window"
  payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
  assert_grep "fatal shutdown" "$HOME_DIR/$payload" \
    "(mm) holding the cursor while the stop is unconfirmed must keep the FINAL window for its wake"
  assert_present "$HOME_DIR/state/observe-app/released" \
    "(mm) a confirmed stop must release the session"
  assert_absent "$HOME_DIR/state/observe-app.check.sh" \
    "(mm) a confirmed stop must give the poll shim back"
  out=$(observe poll app)
  [ -z "$out" ] || fail "(mm) a confirmed stop must be reported once, never every cycle: got '$out'"

  export FM_OBSERVE_MISSING_GRACE=0
  pass "poll: a stop is only declared after the project has been missing for the whole grace window"
else
  pass "poll: stop-confirmation grace skipped (no /proc and no lsof on this host)"
fi

# --- (nn) the pattern is validated as the poll COMPILES it ----------------------
#
# The poll hands grep the anomaly and the event COMBINED, as `(anomaly)|(event)`. Validating
# each flag ALONE therefore validates a string the poll never runs: `--anomaly 'error|'` and
# `--event 'order'` each compile, while `(error|)|(order)` is an empty subexpression. The poll's
# greps are wrapped in `|| true`, so the failure is silent - the anomaly and event COUNTS stay
# non-zero (they come from their own greps) while the matched set is empty, and an empty matched
# set skips the suppression gate, the payload, and the ledger alike. firstmate is then woken
# every cadence period, forever, with no evidence file and no suppression: the exact wake storm
# the ledger exists to prevent.
new_home combined-ere
# GNU grep accepts an empty subexpression; a POSIX-strict grep (macOS/BSD, ugrep, busybox)
# refuses it. So the bug is invisible on a GNU host and fatal on the captain's laptop, and the
# invariant under test is not "this pattern is rejected" but "arm validates the very string the
# poll compiles". Stub a strict grep to prove it on every host.
STRICT_BIN="$HOME_DIR/strict-grep-bin"
REAL_GREP=$(command -v grep)
mkdir -p "$STRICT_BIN"
cat > "$STRICT_BIN/grep" <<EOF
#!/usr/bin/env bash
# A POSIX-strict grep: an empty (sub)expression is an error, as it is on macOS/BSD and ugrep.
for a in "\$@"; do
  case "\$a" in
    *'|)'*|*'(|'*) printf 'grep: empty (sub)expression\n' >&2; exit 2 ;;
  esac
done
exec $(printf '%q' "$REAL_GREP") "\$@"
EOF
chmod +x "$STRICT_BIN/grep"

if err=$(PATH="$STRICT_BIN:$PATH" FM_HOME="$HOME_DIR" "$OBSERVE" \
  arm app --source "file:$LOG" --anomaly 'error|' --event 'order' 2>&1 >/dev/null); then
  fail "(nn) arm must refuse patterns whose COMBINED expression the poll cannot compile"
fi
assert_contains "$err" "combined" \
  "(nn) the refusal must name the combined expression, not leave the captain to guess which flag is bad"
assert_absent "$HOME_DIR/state/observe-app.check.sh" \
  "(nn) a refused combination must not have armed a session that can only wake with no evidence"

# The refusal is about the expression the poll RUNS, never a blanket ban: the same anomaly the
# strict grep compiles on its own still arms.
PATH="$STRICT_BIN:$PATH" FM_HOME="$HOME_DIR" "$OBSERVE" arm app --source "file:$LOG" \
  --anomaly 'error|' >/dev/null 2>&1 \
  || fail "(nn) a pattern the poll CAN compile must still arm"

# And the poll never runs blind on patterns it cannot compile - a session armed against a
# permissive grep can be polled against a strict one, and a session file can be hand-edited. It
# says so once, instead of silently matching nothing forever or storming with no evidence.
new_home blind-session
observe arm app --source "file:$LOG" --anomaly 'ERROR' >/dev/null
sed -i.bak 's/^anomaly=.*/anomaly=ERROR(/' "$HOME_DIR/state/observe-app/session"
printf 'ERROR boom\n' >> "$LOG"
out=$(check app)
[ "$(nlines "$out")" = "1" ] || fail "(nn) a session whose patterns cannot compile must say so: got '$out'"
assert_contains "$out" "blind" "(nn) the wake must say the session can never match, so firstmate re-arms it"
out=$(check app)
[ -z "$out" ] || fail "(nn) an uncompilable session must be reported once, not every sweep: got '$out'"
observe arm app --source "file:$LOG" --anomaly 'ERROR' >/dev/null
assert_absent "$HOME_DIR/state/observe-app/reported-bad-pattern" \
  "(nn) a re-arm with valid patterns must clear the blind-session marker"
pass "arm: the combined expression the poll compiles is what arm validates, and the poll never runs blind"

# --- (oo) an interrupted teardown is finished by the next poll -------------------
#
# release_session gives back everything the session holds over the FLEET: the supervision claim,
# the poll shim, and the fast check cadence every other check is swept at. Marking the session
# terminally gone BEFORE that release left a fatal window - a poll killed in it (FM_CHECK_TIMEOUT,
# a watcher restart) left a session armed but permanently silent: every later poll exited early on
# the marker, while the shim, config/observe.env's fast cadence and the guards' demand for a live
# watcher all outlived the project. Only a manual stop could clear it, which is exactly what the
# self-release exists to avoid.
new_home teardown-crash
CRASH_ENV="$HOME_DIR/config/observe.env"
observe arm app --source "file:$LOG" >/dev/null
sleep 0.1 &
DEAD=$!
wait "$DEAD" 2>/dev/null || true
printf 'ERROR Traceback: the death\n' >> "$LOG"
sed -i.bak "s/^pids=.*/pids=$DEAD/" "$HOME_DIR/state/observe-app/session"

# A reader that exits kills the poll with SIGPIPE at the printf that delivers the stop wake, so
# it dies with the teardown unstarted.
bash "$HOME_DIR/state/observe-app.check.sh" 2>/dev/null | head -n 0 || true
assert_absent "$HOME_DIR/state/observe-app/reported-gone" \
  "(oo) a stop whose wake never went out must not be marked reported"

# The stop was never delivered, so the next poll delivers it AND completes the release.
out=$(check app)
assert_contains "$out" "process stopped" \
  "(oo) a stop wake killed before it was delivered must be re-reported, never silently dropped"
assert_absent "$HOME_DIR/state/observe-app.check.sh" "(oo) the shim must be given back"
assert_absent "$CRASH_ENV" "(oo) the fleet's fast check cadence must be given back"
[ "$(sup_status)" = "0 0 0" ] || fail "(oo) the supervision claim must be dropped, got '$(sup_status)'"

# The other half of the same window: a session already marked gone whose release did not finish -
# the shape a poll killed anywhere inside the teardown leaves behind. The next poll must FINISH
# the release, not exit on the marker and leave the fleet holding a dead session forever.
observe arm app --source "file:$LOG" >/dev/null
sed -i.bak "s/^pids=.*/pids=$DEAD/" "$HOME_DIR/state/observe-app/session"
: > "$HOME_DIR/state/observe-app/reported-gone"
rm -f "$HOME_DIR/state/observe-app/released"
[ "$(sup_status)" = "0 1 1" ] || fail "(oo) the half-torn-down session must start out still claiming a watcher"

out=$(check app)
[ -z "$out" ] || fail "(oo) an already-reported stop must not wake firstmate again: got '$out'"
assert_absent "$HOME_DIR/state/observe-app.check.sh" \
  "(oo) a poll that finds the session already marked gone must finish the release, not leave the shim armed"
assert_absent "$CRASH_ENV" \
  "(oo) a half-released session must never keep the whole fleet on the fast check sweep"
assert_present "$HOME_DIR/state/observe-app/released" "(oo) the release must be completed"
[ "$(sup_status)" = "0 0 0" ] || fail "(oo) a dead project must not keep demanding a watcher, got '$(sup_status)'"
assert_present "$HOME_DIR/state/observe-app/session" "(oo) the session record must still survive for a re-arm"
pass "poll: a teardown interrupted part-way is finished by the next poll, never left armed and frozen"

# --- (pp) a file: clip lands on a whole line ----------------------------------
#
# A backlog larger than the byte cap is clipped to its newest MAX_BYTES, and that clip lands on
# an arbitrary BYTE, so the window it opened started MID-LINE. The fragment was then triaged like
# a real line: it could match the anomaly pattern on nothing but a truncation artifact, hide an
# anomaly whose head was cut off, and enter the suppression ledger under a key no later full copy
# of that line could ever match. The cmd: path already clipped on whole lines; the file: path now
# does too.
new_home fileclip
export FM_OBSERVE_MAX_BYTES=512
pad() { printf '%s\n' "$(printf 'x%.0s' $(seq 1 "$(( ${1} - 1 ))"))"; }  # <n> -> a benign line of exactly n bytes

# Laid out so the clip lands EXACTLY on the "ERROR-free" of a benign line: 5 head pads (815B),
# then "checkpoint saved " (17B) puts the cut at that E, and 489B of trailing pads closes the
# 512-byte window. Cut there, the fragment reads "ERROR-free and healthy" and matches ^ERROR -
# a wake, with a truncation artifact as its only evidence. The whole line never matches.
for _ in 1 2 3 4 5; do pad 163 >> "$LOG"; done
printf 'checkpoint saved ERROR-free and healthy\n' >> "$LOG"
for _ in 1 2 3; do pad 163 >> "$LOG"; done
observe arm app --source "file:$LOG" --anomaly '^ERROR' --from-start >/dev/null

out=$(check app)
[ -z "$out" ] || fail "(pp) a mid-line fragment left by the byte clip must never be triaged as a line: got '$out'"
# The fragment is dropped ONCE: the cursor still advances past the whole read, so the next poll
# is silent rather than re-reading the same clipped backlog forever.
out=$(check app)
[ -z "$out" ] || fail "(pp) the consumed byte-clipped file: window must not re-wake: got '$out'"

# Trimming the head cannot make the observer blind: a whole anomaly after the clip still surfaces.
printf 'ERROR fresh boom\n' >> "$LOG"
out=$(check app)
assert_contains "$out" "1 anomalies" "(pp) a whole anomaly after the clip must still wake firstmate"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep 'ERROR fresh boom' "$HOME_DIR/$payload" "(pp) the whole anomaly line must reach the payload"
unset FM_OBSERVE_MAX_BYTES
pass "poll: a file: window past the byte cap is clipped on whole lines, never mid-line"

# --- (qq) an orphaned shim self-cleans ----------------------------------------
#
# A session dir removed out-of-band left the shim behind: the poll exited silently on the missing
# session file forever, so the watcher kept calling a permanently dead check every sweep while the
# fleet stayed on this session's fast cadence - with nothing left for `status` to name, and stop
# reconciling only if someone thought to run it. The poll is the one component guaranteed to
# notice, so it gives back exactly what a release gives back: its shim, its stamp, its cadence.
new_home orphan
ORPHAN_ENV="$HOME_DIR/config/observe.env"
observe arm app --source "file:$LOG" --cadence 30 >/dev/null
assert_present "$HOME_DIR/state/observe-app.check.sh" "(qq) arm must write the shim"
assert_present "$ORPHAN_ENV" "(qq) arm must take the fast cadence"

rm -rf "$HOME_DIR/state/observe-app"
out=$(check app)
[ -z "$out" ] || fail "(qq) a poll whose session is gone must stay silent: got '$out'"
assert_absent "$HOME_DIR/state/observe-app.check.sh" \
  "(qq) a poll whose session is gone must remove its own shim, not be swept by the watcher forever"
assert_absent "$ORPHAN_ENV" \
  "(qq) an orphaned session must not strand the whole fleet on its fast check cadence"
pass "poll: a shim whose session vanished cleans itself up instead of polling silently forever"

# --- (tt) a file: window ends on a whole line too ------------------------------
#
# (pp) fixed the HEAD of a clipped window; the same defect sat at the TAIL. The poll consumed the
# file all the way to its end, so a file the writer had left MID-LINE handed a fragment to triage
# and then advanced the cursor past it. That is the steady state, not a race: a project logging
# through a block-buffered redirect (`python bot.py > bot.log`, the commonest file: setup) flushes
# on buffer boundaries, so a line is split on essentially every poll - and the two halves match no
# pattern, so the constraint breach this observer EXISTS to catch woke nobody.
new_home filetail
observe arm app --source "file:$LOG" --event 'position [0-9]+ of [0-9]+' >/dev/null

printf 'INFO position 3 o' >> "$LOG"
out=$(check app)
[ -z "$out" ] || fail "(tt) a trailing mid-line fragment must never be triaged as a line: got '$out'"

printf 'f 2 - LIMIT BREACHED\n' >> "$LOG"
out=$(check app)
assert_contains "$out" "1 events in 1 new log lines" \
  "(tt) the split line must reach firstmate as exactly ONE whole line once the writer finishes it"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep 'INFO position 3 of 2 - LIMIT BREACHED' "$HOME_DIR/$payload" \
  "(tt) the constraint breach must reach the payload intact, not as two unmatchable halves"
if grep -q 'position 3 o$' "$HOME_DIR/$payload"; then
  fail "(tt) the held-back fragment must never appear in the payload as a line of its own"
fi

# The stop read is the ONE exception, and it must stay one: a dead writer will never terminate its
# last line, and that unterminated line is the traceback that explains the death. Holding it back
# would wait forever for a newline nobody is left to write, and throw the evidence away.
sleep 0.1 &
DEAD=$!
wait "$DEAD" 2>/dev/null || true
printf 'ERROR fatal: ZeroDivisionError in strategy.py:42' >> "$LOG"
sed -i.bak "s/^pids=.*/pids=$DEAD/" "$HOME_DIR/state/observe-app/session"

out=$(check app)
assert_contains "$out" "process stopped" "(tt) the stopped project must still be reported"
assert_contains "$out" "final log window" "(tt) the stop wake must still carry the final window"
payload=$(printf '%s\n' "$out" | sed 's/.*-> //')
assert_grep 'ZeroDivisionError' "$HOME_DIR/$payload" \
  "(tt) the stop read must FLUSH the dying project's unterminated last line, never hold it back"
pass "poll: a file: window is whole lines at both ends, and only a stop flushes the last fragment"

# --- (uu) discovery must never discover ITSELF ---------------------------------
#
# self_ancestry excluded this script and its PARENTS - a captain's terminal parked in the clone -
# but never its own DESCENDANTS. Every discovery forks subshells (the proc_table stage, the awk
# stage, the command substitutions feeding it) and they inherit the invoking cwd, so run from
# inside a clone they sat in the process table as that project's processes while it was being read.
# IGNORE_COMMS masked them by argv[0] (`bash`), but --all turns that filter off by design: `arm
# --all` from inside a clone pinned three subshells that were dead a second later and, because the
# pid list was not empty, SKIPPED the no-pids banner - so the captain was told stop detection was
# on while the first poll convicted a project of a stop it had never even been running for.
new_home selfdisc
if [ -d /proc ] || command -v lsof >/dev/null 2>&1; then
  out=$(cd "$HOME_DIR/projects/idle" && FM_HOME="$HOME_DIR" "$OBSERVE" list --all 2>/dev/null)
  idle_row=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "idle"')
  assert_contains "$idle_row" "no" \
    "(uu) discovery run from inside a clone must never report its own subshells as that project"
  assert_not_contains "$idle_row" "fm-observe" \
    "(uu) the script's own command line must never surface as a project's running process"

  # ...and that silence is not vacuous blindness: with the filter off, a real app is still pinned,
  # and pinned ALONE - the pid column is the app and nothing else.
  ( cd "$HOME_DIR/projects/idle" && exec sleep 30 ) &
  SELF_APP=$!
  sleep 0.3
  out=$(cd "$HOME_DIR/projects/idle" && FM_HOME="$HOME_DIR" "$OBSERVE" list --all 2>/dev/null)
  kill "$SELF_APP" 2>/dev/null || true
  wait "$SELF_APP" 2>/dev/null || true
  idle_pids=$(printf '%s\n' "$out" | awk -F'\t' '$1 == "idle" { print $3 }')
  [ "$idle_pids" = "$SELF_APP" ] \
    || fail "(uu) --all must pin the real app and nothing else, got '$idle_pids' (app was $SELF_APP)"

  # The banner is the half that matters: with nothing but its own subshells to find, arm --all must
  # pin NO pid and say so loudly, rather than pin them and report stop detection as on.
  out=$(cd "$HOME_DIR/projects/idle" && FM_HOME="$HOME_DIR" "$OBSERVE" arm idle --source "file:$LOG" --all 2>&1)
  assert_contains "$out" "PROCESS-STOP DETECTION IS DISABLED" \
    "(uu) arm --all that can find only its own subshells must say stop detection is off"
  armed_pids=$(sed -n 's/^pids=//p' "$HOME_DIR/state/observe-idle/session")
  [ -z "$armed_pids" ] \
    || fail "(uu) arm must pin no pid at all rather than its own dead-on-arrival subshells, got '$armed_pids'"
  pass "list: discovery excludes the script's own subshells, so --all can never pin them"
fi
