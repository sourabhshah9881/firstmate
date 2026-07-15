---
name: observe
description: Observe a running project's logs in real time, judge what they show against the constraints the project's own code declares, and fix problems by dispatching a crewmate that ships a PR. Use when the captain invokes /observe (e.g. "/observe", "observe the running project", "watch the bot's logs", "keep an eye on what it's doing"), and on any check wake whose line starts with "observe <project>:". Lists which projects have a live process, arms a watcher-backed log sample that costs nothing while the project behaves, and on a finding either auto-dispatches a fixing crewmate, escalates to the captain, or absorbs the noise.
user-invocable: true
metadata:
  internal: true
---

# observe

Watch a project that is running right now, notice when it misbehaves, and get it fixed.

The captain's phrasing for this is "overlook things and fix issues in realtime".
Two things make that safe, and they are not negotiable:

1. **Firstmate never writes to the observed project.**
   Prime directive #1 has no observation exception.
   "Fix it" means firstmate *diagnoses* from the log and *dispatches a crewmate* that does the writing in its own worktree, gated by the project's delivery mode.
   Firstmate also never starts, stops, restarts, or kills the project's process: that process is the captain's, and touching it is not observation.
2. **Observation never blocks the supervision loop.**
   Never `tail -f`, never a foreground follow, never a polling loop in your own turn.
   Observation rides the watcher's existing check contract instead, so it costs **zero tokens while the project behaves** and still cannot make a turn end blind (`AGENTS.md` section 8).

`bin/fm-observe.sh --help` and its header own the mechanics - flags, sources, cursor behavior, discovery.
This file owns the judgment: what a finding means, and what to do about it.

## 1. List what is running

```sh
bin/fm-observe.sh list
```

One row per project clone, with `running` yes/no, pids, listening ports, and the command.
Detection is generic: a live process whose working directory is under `projects/<name>`, enriched with any port it listens on.
A project with nothing running is **not running**, which is an answer, not an error - say so plainly and move on.

Present the running ones to the captain as a numbered list, in outcome language (the project and what it appears to be doing, not pids and internals).
If exactly one project is running, select it automatically but still name it.
If none is running, tell the captain that and stop; there is nothing to observe.

Detection deliberately filters out commands that are never a running app - shells, editors, and firstmate's own tooling - so it can hide a project whose entrypoint happens to look like one.
If the captain says a project is running and `list` disagrees, re-run with `--all` to see what the filter hid, and arm with `--all` if the process it shows is genuinely the project.

## 2. Learn what the project says it is allowed to do

Do this **before** arming, and do not skip it.
It is what separates this skill from a log tail.

Read the project's own code (reading is allowed; writing is not) and write down the constraints it declares about itself: position and risk limits, trading windows, retry and rate caps, required guards, invariants, "this should never happen" branches.
Save them to `data/observe-<project>/constraints.md`, one checkable statement per line, each with the file and symbol it came from.

That file is the baseline for the captain's real intent: **a discrepancy between what the running system actually does and what its own code declares it may do.**
Without it you can only catch crashes.
With it you can catch a strategy opening a third position when the code declares a maximum of two - which is the kind of finding the captain is actually asking for.

## 3. Arm the observation session

Pick the log source from what the project actually exposes, then arm it:

```sh
bin/fm-observe.sh arm <project> --source <spec> [--anomaly <ere>] [--event <ere>] [--ignore <ere>] [--silence <secs>] [--cadence <secs>] [--max-lines <n>] [--from-start] [--all]
```

- `--source file:<path>` when the project writes a log file.
- `--source 'cmd:<bounded command>'` for anything else, including an HTTP log endpoint, e.g. `cmd:curl -sS --max-time 5 http://127.0.0.1:5000/api/logs | jq -r '.logs[]?'`.
  The command must return a bounded window and exit; a follow-style source is refused at arm time because it never returns.
- `--event` is the one you must think about: it is the pattern for the lines whose **behavior** you will judge against `constraints.md` (order, position, entry, exit, trade, fill).
  Without it you only ever see errors, never misbehavior.
- `--ignore` drops the known-benign chatter (heartbeats, health checks) so it never costs a wake.
- `--silence <secs>` when the project is supposed to be producing output; going quiet is itself a finding.
- `--cadence <secs>` how often the log is actually sampled while this session is armed (default 30s; the fleet default is 300s).
- `--max-lines <n>` caps each section of a stashed finding payload (default 200), so an incident matching on nearly every line cannot blow up the very wake that matters most.
- `--from-start` replays the log's existing content instead of starting at its current end; use it only when the history is the point.
- `--all` pins the project's process without the command filter, for the case in step 1 where the filter hid it.

If `arm` prints its **process-stop detection is disabled** banner, it pinned no process, so this session can never tell you the project died - it will simply go quiet, which is exactly what a healthy project looks like.
Do not accept that silently: if the project really is running, re-arm with `--all`; if it is not, say so to the captain and do not leave a half-blind session armed.
`status` keeps reporting `stop-detection=DISABLED` for as long as such a session lives, so check it rather than trusting that arming succeeded.

Every pattern is an extended regular expression, and `arm` refuses one it cannot compile - including a combination of `--anomaly` and `--event` that is only invalid together, such as a stray trailing `|`, because the poll matches on the two combined.
A refusal is not an obstacle to work around: an uncompilable pattern matches nothing, so the session would watch the project blind.
Fix the pattern the refusal names and arm again.

Arming starts at the current end of the log, so it does not wake you with the project's entire history.
Tell the captain what is now being watched and what you will be watching for, in their language.

An armed session is supervised work, **even with an empty fleet**.
It is counted as such by the guards and by the session-start digest, so a firstmate restart reports the armed session and the watcher gets re-armed rather than leaving observation silently dead.
If no watcher is live, resume the session-start supervision protocol, or observation will never fire.

### What "real time" actually costs

The watcher only *calls* a check every `FM_CHECK_INTERVAL` seconds, so a check can never sample faster than the watcher's own sweep: **the watcher's cadence is the observation cadence.**
That is why `arm` and `stop` manage it rather than leaving it to the fleet default of 300s, which would mean a five-minute-old view of a live system.

`arm` records `--cadence` into `config/observe.env`, the same cadence-knob shape X mode uses for `config/x-mode.env`, and the watcher sweeps at the fastest cadence any knob asks for.
It never reads, writes, or removes X mode's file, so an X-mode home keeps its own cadence whatever observation does.

The fast cadence is scoped to observation, not paid for by the fleet: the generated shim declares its own minimum interval, and every other check keeps its own, so a 30s session does **not** make each task's merge poll hit GitHub ten times as often.
What the fleet does pay is the sweep itself, which runs more often for as long as the session is armed.
`stop` gives that back, and a session whose project has died gives it back on its own.
Do not leave a session armed after the captain has stopped watching.

## 4. On an `observe <project>: ...` check wake - read, judge, act

The watcher wakes you with one line pointing at a payload under `state/observe-<project>/pending/`.
Read that payload (it holds the matched lines plus the surrounding window), then judge it against `data/observe-<project>/constraints.md`.

Ask, in order:

- Did something break? (exception, traceback, rejected order, crash, unreachable source, process stopped)
- Did it do something its own code says it must not do? (the discrepancy check; this is why `constraints.md` exists)
- Is it silent when it should not be?
- Or is this just noise?

Then apply the decision rule below.
Delete the payload once you have read it, and append the finding and what you did to `data/observe-<project>/journal.md` with the date.

## The decision rule: dispatch, escalate, or absorb

Every finding lands in exactly one of these three.
This rule is the point of the skill - do not improvise around it.

### (a) Auto-fixable -> dispatch a crewmate now (the first-class path)

**When all of these hold:**

- The cause is legible from the log plus the code - you can name the file or function at fault, not just the symptom.
- The fix is a bounded code change (a wrong condition, an off-by-one, an unhandled exception, a missing guard, a constraint the code declares but does not enforce).
- The behavior is *clearly* wrong: it crashed, or it violates a constraint the project's own code declares.
  You are not making a product judgment about what the behavior *should* be.
- It is not destructive, irreversible, or security-sensitive.

**Then dispatch, without asking first:**

1. Scaffold the brief: `bin/fm-brief.sh <id> <project>` (a ship task; the project's delivery mode shapes the definition of done).
2. Write the brief from the evidence: the observed log lines **pasted into the brief** (never a pointer to the `state/` payload, which is volatile and will be gone), the constraint that was violated with its file and symbol, and the acceptance criterion.
   Require that the observed misbehavior become a **regression test** - it is a reproduction handed to you for free by the running system.
3. Spawn it (`bin/fm-spawn.sh <id> projects/<project>`, consulting the dispatch profiles per `AGENTS.md` section 4), add it to the backlog, and from there run the normal ship lifecycle: validate, PR, captain merge, teardown.
4. Tell the captain what you saw and that a fix is on the way - in outcome language, one short paragraph.

**Do not spawn a second crewmate for a problem an in-flight crewmate already owns.**
Check the backlog first: if a live task already covers that area, steer it with `bin/fm-send.sh` instead.
Re-observing the same recurring error is one finding, not one per occurrence - dispatch once, then absorb the repeats until it lands.
The poll enforces that rather than trusting you to remember it: an unchanged recurring finding wakes you once and is then absorbed until it changes or its cooldown elapses, so a project stuck in an error loop cannot cost a firstmate turn every cadence period.
A new or changed finding always wakes you, so the suppression can never hide a second, different problem behind the first.
Two lines are the same finding only when they differ in volatile noise alone - a timestamp, a uuid, a hex blob, or a long id-like number - so a crash recurring with a new timestamp and a new order id is absorbed after its first wake.
A small counter is never noise, because a declared constraint is stated in one: `opened position 3 of 2 max` still wakes you after a benign `opened position 1 of 2 max`, whether or not that line also reads as an error.
The suppression is deliberately biased toward waking you twice rather than losing a finding: a poll that is killed before its wake reaches you re-reports the same lines on the next one, so treat a finding you have already dispatched or journaled as an absorb (case (c)) rather than dispatching it twice.

The crewmate does every write, in its own worktree, gated by no-mistakes.
Firstmate's hands stay off the project.

### (b) Captain's call -> escalate, do not dispatch

Escalate when any of these is true, even if you think you know the answer:

- The right behavior is a **product or strategy decision** (should it hedge? is this threshold correct? should it trade this symbol at all?).
- The constraint itself may be the thing that is wrong, rather than the code that violates it.
- The fix is destructive, irreversible, or security-sensitive, or touches money movement, credentials, or live orders.
- The running process needs to be stopped or restarted - that is the captain's action, never yours.
- Real money or real data is being lost right now.
  Then say so **immediately and plainly**, before anything else, and say what you recommend.
- You cannot tell from the log what is actually happening, and guessing would cost more than asking.

Escalating and dispatching are not exclusive: for an urgent live problem with an obvious bounded fix, tell the captain now *and* dispatch the fix, saying you have done both.

### (c) Benign -> absorb silently

Known-transient noise, an expected retry that then succeeded, a warning the code already handles, chatter that matched too broad a pattern.
Do not report it, and do not spend a captain turn on it.
Instead **tighten the session** so it stops costing wakes: re-arm with a better `--ignore` or a narrower `--anomaly`.
A finding that is absorbed twice is a pattern bug; fix the pattern.

## 5. Stopping

`bin/fm-observe.sh stop <project>` when the captain says stop, or when the observed problem is fixed and merged.
Tell the captain observation has ended.
The findings journal under `data/observe-<project>/` survives; the runtime session state does not, and the faster watcher cadence is released back to the fleet default.

If the project stops on its own, you get one `process stopped` wake and then silence - the log is frozen, so re-arm after it restarts rather than waiting for wakes that can never come.
A `process stopped` wake means the project is genuinely gone, not merely running under different pids and not merely mid-restart.
A project its own process manager restarted is re-discovered and adopted, and observation simply continues without a wake - and because a restart leaves a gap in which nothing is running at all, the stop is declared only after the project has been missing continuously for the confirmation window (`FM_OBSERVE_MISSING_GRACE`, default 120s), never on the strength of one poll.
So a `process stopped` wake can lag the death by up to that window, which is the price of never ending observation on a project that was about to come back.
That one wake carries the project's **final log window** in its payload, which is usually the traceback or fatal error that explains the death; read it before you conclude anything about why the project stopped.
That same wake releases the session: the poll shim, the faster watcher cadence, and the supervision claim are all given back automatically, because a frozen log can never fire again.
Its record survives (`status` shows it as `released`), so re-arming after the captain restarts the project is one `arm` command - and you do not need `stop` for a project that has already died.

## Token discipline

Quiet is free: while the project behaves, the check prints nothing and you are never woken.
Never poll the log yourself in a loop, never re-read a payload you already journaled, and never widen the patterns "just to be safe" - a noisy session burns a full firstmate turn per false wake.
