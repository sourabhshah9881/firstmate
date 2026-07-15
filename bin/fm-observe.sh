#!/usr/bin/env bash
# Observe a running project: discover it, arm a log watch, and sample that log on
# the watcher's own check cadence. The mechanics of the /observe skill live here;
# the judgment (what a finding means, and whether to dispatch a crewmate, escalate,
# or absorb) lives in .agents/skills/observe/SKILL.md.
#
# Subcommands (see --help):
#   list                     which projects have a live process (generic, not per-project)
#   arm <project> --source   arm an observation session for a project
#   poll <project>           sample the log; the body of state/observe-<project>.check.sh
#   status [<project>]       show armed sessions
#   stop <project>           disarm a session
#
# WHY A CHECK SHIM, NOT `tail -f`: firstmate must never block its supervision loop
# (AGENTS.md section 8). `arm` therefore writes state/observe-<project>.check.sh and
# rides the existing per-task check contract - the watcher runs each *.check.sh every
# FM_CHECK_INTERVAL seconds under an FM_CHECK_TIMEOUT cap, and treats OUTPUT as "wake
# firstmate" and SILENCE as "keep sleeping". `poll` prints exactly ONE line, and only
# when something is worth a firstmate turn, so observation costs zero tokens while the
# project behaves. An armed session is a reason to keep the watcher armed even with an
# empty fleet, and that is enforced rather than merely documented: fm_supervision_status
# (bin/fm-supervision-lib.sh) counts state/observe-*/session as supervised work, so
# fm-guard.sh, fm-turnend-guard.sh, and the fm-session-start.sh digest all treat an armed
# session like an in-flight task and a restart re-arms the watcher instead of silently
# dropping observation while config/observe.env keeps speeding the fleet up.
#
# CADENCE: the watcher only CALLS a *.check.sh every FM_CHECK_INTERVAL seconds (default
# 300), so a per-check cadence faster than the watcher's own sweep is impossible - the
# watcher's cadence IS the observation cadence. `arm` therefore records --cadence (default
# 30s) into config/observe.env, the same cadence-knob shape X mode uses for config/x-mode.env,
# and bin/fm-watch.sh reads it each cycle and sweeps at the FASTEST cadence any armed
# knob asks for. That never slows an X-mode home down and never touches its file. The
# knob is scoped to the session: `stop`, and a self-release once the observed process is
# confirmed gone, remove it once the last live session is disarmed.
# The fast sweep speeds up ONLY observation: the generated shim declares its own
# `# fm-check-interval:` (the check contract's rule 3, owned by bin/fm-watch.sh's header),
# and every other check keeps its own - so a 30s session no longer makes each task's merge
# poll shell out to gh ten times as often for the life of the session.
#
# A `cmd:` source is bounded by FM_OBSERVE_SOURCE_TIMEOUT (default 10s) so even a
# misconfigured source can never strangle the watcher; `arm` additionally refuses
# follow-style sources (tail -f, journalctl --follow, docker/kubectl logs -f), which
# would block by design.
#
# SOURCES:
#   file:<path>   tail a log file by byte offset; survives truncation and rotation. The window
#                 is WHOLE LINES at both ends, so a mid-line fragment is never triaged as a
#                 line: a backlog past the byte cap loses its clipped leading fragment, and a
#                 file the writer left mid-line holds its trailing fragment back for the next
#                 poll to read as one completed line. The stop read is the exception - a dead
#                 writer will never finish its last line, and that line is the traceback that
#                 explains the death - so it flushes the fragment (read_file_source)
#   cmd:<shell>   stdout of a bounded shell command is the recent log window; the cursor
#                 is the whole PREVIOUS window, and the new lines are whatever follows the
#                 two windows' overlap, so an overlapping window re-emits nothing whatever
#                 its size, and a line hidden between repeated identical lines is never
#                 dropped (read_cmd_source owns the reconciliation). This covers HTTP log
#                 endpoints, e.g.
#                 cmd:curl -sS --max-time 5 http://127.0.0.1:5000/api/logs | jq -r '.logs[]?'
#
# WHAT COUNTS AS NOTEWORTHY (cheap bash triage; firstmate does the judging):
#   - anomaly regex matched (default covers error/exception/traceback/fatal/panic)
#   - event regex matched (opt-in: the lines whose BEHAVIOR firstmate must judge
#     against the project's declared constraints, e.g. order/position lines)
#   - the log source went unreachable, or the app stopped (see STOP DETECTION below)
#   - silence past --silence seconds, when output was expected
#
# STOP DETECTION: a dead recorded pid is a suspicion, never the verdict, and one poll is
# never enough to convict. A project restarted by its own process manager - pm2, systemd, a
# supervisor, a full-restart reloader - comes back under NEW pids, so every pid recorded at
# arm time is dead while the project is very much alive. Reporting that as a stop would end
# observation (the session releases itself, irreversibly) on a project that is still running.
# So once every recorded pid is dead, the poll re-runs the SAME generic discovery `list` uses
# (running_processes: a live process whose cwd is under projects/<name>), and adopts whatever
# it finds into the session record instead of declaring a stop.
#
# Discovery finding nothing is still not a verdict, because a restart has a GAP - systemd's
# RestartSec, a pm2 backoff, a reloader that tears down before it rebuilds - in which the old
# process is gone and the new one does not exist yet. A poll landing in that gap sees exactly
# what a real death looks like. So the project must be MISSING CONTINUOUSLY for
# FM_OBSERVE_MISSING_GRACE seconds (default 120, which comfortably covers an ordinary
# process-manager restart) before the stop is declared: the first missing poll only stamps
# state/observe-<project>/missing-since, and any later poll that re-discovers a live process
# adopts it, clears the stamp, and carries on silently - a restart never costs a false stop
# wake and never releases the session. While the stop is unconfirmed the poll also holds the
# log cursor where it is, so the final window is still unread when the grace elapses and the
# stop wake carries it as evidence rather than a poll during the gap having consumed it.
# Only once the grace has elapsed is the project stopped: one wake carrying the last readable
# log window, then the session releases itself. The rescan runs only on the rare
# all-pids-dead path, so the steady-state poll pays nothing for it.
#
# All of that rests on arm having pinned at least one pid, and discovery is a filter, so it can
# come up empty on a project that is running (its entrypoint reads as a shell or an agent tool).
# A session with no pinned pid has stop detection OFF - any_pid_alive treats an empty list as
# "liveness is not our signal" - so arm says so in a banner nobody can miss, `status` keeps
# saying it for the session's whole life, and `arm --all` is the escape hatch that pins the pids
# `list --all` can see. The rule --all selects is RECORDED in the session, because arm and the
# poll must answer "is this project running" identically: a poll re-discovering under a stricter
# rule than arm pinned with would find nothing and convict a live project of stopping.
#
# That self-release is ORDERED so a poll killed inside it leaves a state the next poll finishes:
# the wake is printed first (nothing else could recover it - releasing the shim first would take
# away the poll that would re-report the stop), then the obligations are given back (the
# supervision claim, the shim, the fast cadence), and only THEN is the session marked terminally
# gone. Marking it gone first left a session that was armed but permanently silent: every later
# poll exited early on the marker while the shim, the sped-up sweep, and the guards' demand for
# a live watcher all outlived the project. Releasing is idempotent, so a poll that finds the
# session already marked gone finishes the release rather than returning silently - reaching
# that line at all proves a previous teardown did not complete, because a completed one removes
# the shim this poll ran from.
# Everything else is absorbed silently, as is a repeat of a finding already reported (see
# the suppression ledger below). Matching is case-insensitive ERE.
#
# PATTERNS ARE VALIDATED AS THE POLL WILL COMPILE THEM, not one by one: the poll hands grep the
# anomaly and the event COMBINED, as `(anomaly)|(event)`, so that combined string is what arm
# validates (matched_ere builds it for both, so the validated string and the compiled string are
# the same string by construction). A pattern grep cannot compile makes it exit 2 having printed
# nothing, straight into the poll's `|| true`, which silently empties that grep's result - so an
# unvalidated pattern either blinds the session outright (an --ignore that drops the whole
# window) or wakes firstmate every cadence period with no evidence and nothing to suppress.
#
# On a wake, the full new window is stashed at state/observe-<project>/pending/<ts>.log
# and the one printed line points at it, so the wake reason stays compact and firstmate
# reads the evidence only when it is actually woken. Both sections of that payload are
# capped at --max-lines, so an incident that matches on nearly every line cannot blow up
# the very wake that matters most.
#
# A project stuck in an error loop emits a fresh matching line every sweep, and each wake
# costs a full firstmate turn. So every matched line that actually rides in the payload
# firstmate is woken with is recorded in a per-session ledger, and a finding wakes only when
# it carries a line NOT already reported within FM_OBSERVE_REPEAT_COOLDOWN seconds. A new or
# changed finding always wakes, a first occurrence is never suppressed, and an incident whose
# matched lines vary from sweep to sweep - or shrink back to an already-reported subset - is
# still absorbed, which a hash of the whole matched set could not do. That is what makes the
# skill's "dispatch once, then absorb the repeats until it lands" mechanical rather than a hope.
#
# WAKE DURABILITY: a poll may be killed at any moment - the watcher caps every check at
# FM_CHECK_TIMEOUT, and a watcher restart takes its check child with it. So nothing that
# CONSUMES a finding happens before the wake that carries it is actually out: the log cursor
# is committed (commit_cursor) and the suppression ledger is stamped (record_reported_lines)
# only AFTER the payload is written and the wake line is printed. A poll killed before that
# re-reads the same window on the next poll and reports it again. The failure mode is one
# duplicate wake, which the ledger makes cheap, never a finding consumed by a poll that died
# before anyone was woken - which no later poll could recover, because the lines are gone.
#
# LINE IDENTITY (normalize_key owns it, and it is ONE rule for every matched line): a line is
# the same finding as another when they differ only in VOLATILE NOISE. Volatile noise is a
# timestamp (ISO, date, clock time), a uuid, a hex blob, and a digit run of FOUR OR MORE digits -
# an id, an epoch, a sequence number. A digit run of THREE OR FEWER digits is a SMALL COUNTER and
# is never normalized, because there the number IS the signal: "opened position 3 of 2 max" is a
# breach of a constraint that "opened position 1 of 2 max" satisfies, and collapsing both to one
# key let the benign event absorb the breach. So a crash recurring with a new timestamp and a new
# order id is one finding and wakes once, while a differ-by-counter line is a different finding
# and always wakes - whether it matched the anomaly regex, the event regex, or both.
# The rules run longest volatile form first - timestamp, then uuid, then hex blob, then bare digit
# run - so each collapses WHOLE and no narrower rule can bite a longer token into pieces that no
# later rule still recognizes, which would leave the key varying with the very id it must erase.
#
# This script only ever READS a project. It never writes to one, and never starts,
# stops, or restarts a project's process (AGENTS.md prime directive #1).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="$FM_HOME/data"
PROJECTS="$FM_HOME/projects"

# The watcher gates each check on a per-check stamp it names itself, and the shim's writer
# must retire that stamp with the shim; fm_check_stamp is the one owner of that name.
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"

SOURCE_TIMEOUT=${FM_OBSERVE_SOURCE_TIMEOUT:-10}
MAX_BYTES=${FM_OBSERVE_MAX_BYTES:-262144}
PENDING_KEEP=${FM_OBSERVE_PENDING_KEEP:-20}
# Seconds an ALREADY-REPORTED finding stays absorbed after it has woken firstmate once.
REPEAT_COOLDOWN=${FM_OBSERVE_REPEAT_COOLDOWN:-900}
# Normalized matched lines kept in the suppression ledger; the newest survive.
LEDGER_KEEP=${FM_OBSERVE_LEDGER_LINES:-1000}
# Seconds a project must be CONTINUOUSLY missing - every recorded pid dead AND discovery
# finding nothing - before its stop is declared. It covers the gap a process manager leaves
# between the old process exiting and the new one appearing, so a restart is never mistaken
# for a death and the session is never released out from under a live project.
MISSING_GRACE=${FM_OBSERVE_MISSING_GRACE:-120}
case "$MISSING_GRACE" in ''|*[!0-9]*) MISSING_GRACE=120 ;; esac
# Seconds between watcher check sweeps while a session is armed. The watcher's own poll
# cycle (FM_POLL, default 15s) is the real floor on responsiveness, so a cadence below it
# buys nothing.
DEFAULT_CADENCE=30

DEFAULT_ANOMALY='error|exception|traceback|fatal|panic|critical|unhandled|refused|timed out'

# Commands that are never evidence of a "running project": interactive shells, editors,
# pagers, VCS, multiplexers, the agent CLIs, and firstmate's own toolbelt. A captain's
# terminal, or firstmate's own machinery, sitting in a clone must not read as a live app.
# Deliberately excludes app runners (python, node, npm, cargo, java, ruby, go), which are
# exactly the evidence being looked for.
IGNORE_COMMS='bash|sh|zsh|dash|fish|ksh|csh|tcsh|tmux|zellij|screen|git|ssh|vim|nvim|emacs|nano|less|more|man|watch|tail|cat|claude|codex|opencode|grok|pi|treehouse|no-mistakes|tasks-axi|gh|gh-axi|lavish-axi|chrome-devtools-axi|shellcheck|fm-[a-z-]*\.sh'

# Interpreters that REPLACE the script's name in argv[0] with their own. A `#!/usr/bin/env node`
# script - which is what gh-axi, tasks-axi, lavish-axi and chrome-devtools-axi all are - is exec'd
# by the kernel as `node /path/to/gh-axi`, so its argv[0] basename is `node`, and `node` is
# deliberately NOT in IGNORE_COMMS because `node server.js` is exactly the evidence being looked
# for. Testing argv[0] alone therefore made every node-based entry above unmatchable: firstmate
# running `gh-axi pr list` inside a clone read as that project RUNNING, and arming on it pinned a
# pid that was gone seconds later, so the poll declared a false stop and irreversibly released the
# session for a project that was never up. So when argv[0] is one of these, the filter is applied
# to the SCRIPT it is running instead (the first argument that is not a flag). Safe by
# construction: a genuine `node server.js` yields `server.js`, which is in no ignore list.
INTERPRETER_COMMS='node|nodejs|bun|deno'

usage() {
  cat <<'EOF'
Usage:
  fm-observe.sh list [--all]
      One line per project clone: project, running yes/no, pids, listening ports,
      command. Evidence is a live process whose working directory is under
      projects/<name>. --all skips the shell/editor/agent command filter.

  fm-observe.sh arm <project> --source <spec> [options]
      Arm an observation session and write state/observe-<project>.check.sh.
      --source file:<path> | cmd:<shell command>   (required)
      --all              pin the project's pids without the shell/editor/agent command
                         filter, exactly as `list --all` sees them. Recorded in the
                         session, so the poll re-discovers under the same rule. Use it
                         when `list` says the project is not running but `list --all`
                         shows it - otherwise no pid is pinned and a process stop can
                         never be detected (arm says so loudly, and status keeps saying it)
      --anomaly <ere>    lines that mean something broke
                         (default: error|exception|traceback|fatal|panic|...)
      --event <ere>      lines whose behavior firstmate must judge against the
                         project's declared constraints (default: none)
      --ignore <ere>     lines to drop before triage (default: none)
      --silence <secs>   wake if the log goes quiet this long (default: 0 = off)
      --cadence <secs>   how often the watcher samples the log while this session
                         is armed (default: 30; the fleet default is 300). Written
                         to config/observe.env and released by stop.
      --max-lines <n>    cap on each section of the stashed payload (default: 200,
                         minimum 1; a payload with no evidence is never a wake)
      --from-start       replay existing log content instead of starting at the
                         current end of the log (default: start at the end)
      A pattern grep cannot compile is refused, because it would match nothing and
      leave the session blind. The poll matches on --anomaly and --event COMBINED,
      as ((anomaly)|(event)), so that combined expression is validated too: two
      patterns that are only invalid together (a stray trailing |) are refused.

  fm-observe.sh poll <project>
      Sample the log. Prints ONE line iff firstmate should wake, nothing otherwise.
      This is the body of the generated check shim; the watcher calls it. A repeat
      of a finding already reported is absorbed until it changes or its cooldown
      (FM_OBSERVE_REPEAT_COOLDOWN, default 900s) elapses. A project whose recorded
      pids are all dead is re-discovered before anything is reported, so a restart
      under a process manager is adopted rather than mistaken for a stop. Only once
      discovery has found nothing for FM_OBSERVE_MISSING_GRACE seconds (default 120,
      which covers the gap a process manager leaves mid-restart) is the stop reported,
      once, and the session releases itself: the shim and the fast watcher cadence go
      back, and its record remains. The log cursor and the suppression ledger are both
      committed only after that wake is printed, so a poll killed mid-flight re-reports
      its finding rather than swallowing it.

  fm-observe.sh status [<project>]
      Show sessions, their state (armed, or released after the project stopped),
      their source, whether process-stop detection is on for them, and pending
      finding payloads.

  fm-observe.sh stop <project>
      Disarm: remove the check shim and the session's runtime state, and release
      this session's watcher cadence. The findings journal under
      data/observe-<project>/ is kept. Not needed for a project that already died -
      that session released itself; re-arm it instead once the project is back.
EOF
}

die() { printf 'fm-observe: %s\n' "$1" >&2; exit 1; }

now_epoch() { date +%s; }

# --- process discovery ------------------------------------------------------
#
# Emits "pid<TAB>ppid<TAB>cwd<TAB>command" for every process. Uses /proc where available
# (Linux/WSL) and falls back to lsof (macOS/BSD). Prints nothing when neither is available,
# which reads as "nothing running" rather than an error, so discovery degrades quietly.
#
# A process whose cwd or argv cannot be read is still emitted, with that field empty. It can
# never be a candidate (running_processes tests both), but it may be the missing LINK in some
# other process's parent chain, and that chain is how a process is recognised as one of this
# script's own (see the descendants exclusion in running_processes). Dropping the row would
# break the chain and let the process at its far end read as a running app.

self_ancestry() {  # pids of this script and its parents, never candidates
  local pid=$$ ppid
  while [ -n "$pid" ] && [ "$pid" != "0" ] && [ "$pid" != "1" ]; do
    printf '%s\n' "$pid"
    ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ') || break
    [ -n "$ppid" ] || break
    pid=$ppid
  done
}

proc_table() {
  # Default IFS, stated rather than inherited: argv is joined below with "${args[*]}", whose
  # separator IS the first character of IFS.
  local IFS=$' \t\n'
  local d pid ppid cwd cmd arg args stat
  if [ -d /proc ] && [ -r /proc/self/cwd ]; then
    # `2>/dev/null` precedes every /proc redirect below, and must: bash applies redirections
    # left to right, so a trailing one is not yet in place when the input redirect it was meant
    # to silence fails. A pid that exits mid-scan - the common case, this walks the whole process
    # table - would otherwise print a "No such file or directory" line straight to the watcher's
    # stderr on every discovery.
    for d in /proc/[0-9]*; do
      pid=${d#/proc/}
      # The parent, straight out of /proc/<pid>/stat, forklessly. Its comm field is
      # parenthesised and may itself contain spaces and parens, so the fields are taken from
      # after the LAST ')': what follows is "<state> <ppid> ...".
      ppid=''
      if read -r stat 2>/dev/null < "$d/stat"; then
        stat=${stat##*') '}
        stat=${stat#* }
        ppid=${stat%% *}
      fi
      case "$ppid" in ''|*[!0-9]*) ppid='' ;; esac
      cwd=$(readlink "$d/cwd" 2>/dev/null) || cwd=''
      # argv is read with bash's own NUL-delimited read rather than a `tr | sed` pipeline: this
      # runs once per process on EVERY discovery, and discovery runs inside a watcher check under
      # FM_CHECK_TIMEOUT, so a pipeline here cost two forks per process - thousands of forks per
      # call on a busy host - to produce a string bash can build for free. The `|| [ -n "$arg" ]`
      # keeps a final argument the kernel did not NUL-terminate.
      args=()
      while IFS= read -r -d '' arg || [ -n "$arg" ]; do
        [ -n "$arg" ] && args+=("$arg")
      done 2>/dev/null < "$d/cmdline"
      cmd=''
      [ "${#args[@]}" -gt 0 ] && cmd="${args[*]}"
      # A kernel thread or a zombie has an empty argv; comm is all it has left.
      [ -n "$cmd" ] || read -r cmd 2>/dev/null < "$d/comm" || cmd=''
      printf '%s\t%s\t%s\t%s\n' "$pid" "$ppid" "$cwd" "$cmd"
    done
    return 0
  fi
  command -v lsof >/dev/null 2>&1 || return 0
  lsof -a -d cwd -F pn 2>/dev/null | awk '
    /^p/ { pid = substr($0, 2); next }
    /^n/ { if (pid != "") printf "%s\t%s\n", pid, substr($0, 2) }
  ' | while IFS=$'\t' read -r pid cwd; do
    # One ps per process, for the parent and the argv together: the parent is not enrichment
    # here, it is what keeps this script's own subshells out of its own results.
    stat=$(ps -o ppid=,args= -p "$pid" 2>/dev/null | sed 's/[[:space:]]*$//')
    [ -n "$stat" ] || continue
    stat=${stat#"${stat%%[![:space:]]*}"}
    case "$stat" in
      *[[:space:]]*) ppid=${stat%%[[:space:]]*}; cmd=${stat#*[[:space:]]} ;;
      *) ppid=$stat; cmd='' ;;
    esac
    cmd=${cmd#"${cmd%%[![:space:]]*}"}
    case "$ppid" in ''|*[!0-9]*) ppid='' ;; esac
    printf '%s\t%s\t%s\t%s\n' "$pid" "$ppid" "$cwd" "$cmd"
  done
}

# pid -> listening ports, best effort via ss then lsof. A project with no listening
# socket is still "running"; ports are enrichment, never the test.
port_table() {
  if command -v ss >/dev/null 2>&1; then
    ss -ltnpH 2>/dev/null | awk '
      {
        local_addr = $4
        sub(/.*:/, "", local_addr)
        n = split($0, parts, "pid=")
        for (i = 2; i <= n; i++) {
          pid = parts[i]
          sub(/[^0-9].*/, "", pid)
          if (pid != "") printf "%s\t%s\n", pid, local_addr
        }
      }'
    return 0
  fi
  command -v lsof >/dev/null 2>&1 || return 0
  lsof -nP -iTCP -sTCP:LISTEN -F pn 2>/dev/null | awk '
    /^p/ { pid = substr($0, 2); next }
    /^n/ {
      addr = substr($0, 2)
      sub(/.*:/, "", addr)
      if (pid != "") printf "%s\t%s\n", pid, addr
    }'
}

# Emits "project<TAB>pid<TAB>ports<TAB>command" for every live project process.
#
# The cwd-to-project match, the self exclusion, the ignore filter and the port join are ONE awk
# pass over the process table, not a shell loop. In a shell loop each of them cost a fork per
# process - a command substitution to match the cwd alone - and this runs inside a watcher check
# bounded by FM_CHECK_TIMEOUT, on every poll for a project whose processes have respawned and on
# every poll for the whole missing-grace window. Thousands of forks per call would stall the very
# poll loop the observation session sped up.
#
# This script must never discover ITSELF. Its own ancestors are excluded because a captain runs it
# from a terminal that is plausibly cd'd into the very clone being observed. Its own DESCENDANTS
# are excluded because they inherit that same cwd: every discovery forks subshells (the proc_table
# stage, this awk stage, the command substitutions feeding it), and they sit in the process table
# while it is being read. On the default path IGNORE_COMMS masked them (their argv[0] is `bash`),
# but `--all` turns that filter off by design - and then `arm --all` run from inside the clone
# pinned three subshells that were dead a second later, skipped the no-pids banner because the pid
# list was not empty, and had the first poll convict a live project of stopping. Ancestors need a
# walk UP from this script (self_ancestry), descendants a walk up from each candidate until the
# chain reaches this script, so both directions are closed and no invocation can find itself.
#
# Everything awk needs is handed over through the ENVIRONMENT, never `-v`: -v processes backslash
# escapes, and IGNORE_COMMS contains `\.`, so -v would quietly hand awk a different regex than the
# one written above.
running_processes() {  # [--all] [<subjects>]
  local all=${1:-} subjects=${2:-}
  proc_table | FM_OBS_PROJECTS="$PROJECTS" FM_OBS_IGNORE="$IGNORE_COMMS" \
    FM_OBS_INTERP="$INTERPRETER_COMMS" FM_OBS_ALL="$all" FM_OBS_SELF="$$" \
    FM_OBS_SUBJECTS="$subjects" \
    FM_OBS_ANCESTRY="$(self_ancestry)" FM_OBS_PORTS="$(port_table)" \
    awk -F'\t' '
    function base(s) {
      sub(/^.*\//, "", s)
      # A login shell sets argv[0] to "-zsh"/"-bash". Without stripping that dash, a captains
      # own terminal sitting in a clone reads as a running app, which is how this filter is most
      # likely to lie.
      sub(/^-/, "", s)
      return s
    }
    # The command the ignore filter must judge: argv[0], unless argv[0] is an interpreter that
    # took the place of the script name there (see INTERPRETER_COMMS), in which case it is the
    # script - the first argument that is not a flag, so `node --enable-source-maps /path/gh-axi`
    # is still recognised as gh-axi.
    function subject(cmd,   n, a, i, b) {
      n = split(cmd, a, /[ \t]+/)
      if (n == 0) return ""
      b = base(a[1])
      if (tolower(b) ~ interp_re) {
        for (i = 2; i <= n; i++) {
          if (substr(a[i], 1, 1) == "-") continue
          return base(a[i])
        }
      }
      return b
    }
    # Ports are enrichment, never the test, but they are still reported smallest-first and
    # without repeats, exactly as the `sort -un` this replaced did.
    function join_ports(s,   n, a, i, j, t, out) {
      n = split(s, a, ",")
      for (i = 2; i <= n; i++) {
        t = a[i]; j = i - 1
        while (j >= 1 && a[j] + 0 > t + 0) { a[j + 1] = a[j]; j-- }
        a[j + 1] = t
      }
      out = a[1]
      for (i = 2; i <= n; i++) out = out "," a[i]
      return out
    }
    # True for this script and anything it forked, however deep. The chain is walked with a hop
    # cap so a truncated or recycled ppid that pointed back into its own chain could only cost a
    # bounded walk, never hang the watcher check this runs inside. A chain that runs out - the
    # parent exited and was not in the table - is NOT this scripts, so the process is kept: a
    # missing link must lose the process nothing, it must only fail to exclude it.
    function is_self(pid,   p, hops) {
      p = pid
      for (hops = 0; hops < 64; hops++) {
        if (p == "" || p == "0" || p == "1") return 0
        if (p == self) return 1
        if (!(p in parent)) return 0
        p = parent[p]
      }
      return 0
    }
    BEGIN {
      all = ENVIRON["FM_OBS_ALL"]
      self = ENVIRON["FM_OBS_SELF"] ""
      ignore_re = "^(" ENVIRON["FM_OBS_IGNORE"] ")$"
      interp_re = "^(" ENVIRON["FM_OBS_INTERP"] ")$"
      prefix = ENVIRON["FM_OBS_PROJECTS"] "/"
      plen = length(prefix)
      n = split(ENVIRON["FM_OBS_ANCESTRY"], a, "\n")
      for (i = 1; i <= n; i++) if (a[i] != "") anc[a[i]] = 1
      n = split(ENVIRON["FM_OBS_PORTS"], a, "\n")
      for (i = 1; i <= n; i++) {
        if (split(a[i], p, "\t") != 2 || p[1] == "" || p[2] == "") continue
        key = p[1] SUBSEP p[2]
        if (key in seenport) continue
        seenport[key] = 1
        ports[p[1]] = (p[1] in ports) ? ports[p[1]] "," p[2] : p[2]
      }
      # The set of command subjects arm pinned. When present, re-discovery keeps only a
      # candidate whose subject matches one of them, so a bare shell cwd-ed into the clone
      # is never adopted as the project - even under --all, where the ignore filter is off.
      # Absent (an older shim, or arm-time discovery that pins nothing yet) means no
      # constraint, so behaviour is unchanged.
      nsub = split(ENVIRON["FM_OBS_SUBJECTS"], sv, /[ \t]+/)
      for (i = 1; i <= nsub; i++) if (sv[i] != "") { wanted[sv[i]] = 1; havewanted = 1 }
    }
    # Two passes, because a candidates parent can appear anywhere in the table - after it, or
    # among the rows that carry no cwd at all. The whole parent map must therefore be built
    # before any candidate is judged.
    {
      pid = $1 ""; ppid = $2 ""; cwd = $3; cmd = $4
      if (pid == "") next
      if (ppid != "") parent[pid] = ppid
      if (cmd == "") next
      if (substr(cwd, 1, plen) != prefix) next
      proj = substr(cwd, plen + 1)
      sub(/\/.*$/, "", proj)
      if (proj == "") next
      c_pid[++c] = pid; c_proj[c] = proj; c_cmd[c] = cmd
    }
    END {
      for (i = 1; i <= c; i++) {
        pid = c_pid[i]
        if (pid in anc) continue
        if (is_self(pid)) continue
        subj = subject(c_cmd[i])
        if (all != "--all" && tolower(subj) ~ ignore_re) continue
        if (havewanted && !(subj in wanted)) continue
        out = (pid in ports) ? join_ports(ports[pid]) : "-"
        if (out == "") out = "-"
        printf "%s\t%s\t%s\t%s\t%s\n", c_proj[i], pid, out, c_cmd[i], subj
      }
    }'
}

# The pids of a project's live processes, from the one generic discovery above. Arm records
# them, and the poll re-runs this before it may declare a project stopped, so both answer
# "is this project running" the same way and neither carries its own copy of the rule.
#
# That is exactly why --all is PERSISTED into the session record rather than being an arm-time
# convenience: a session armed with the ignore filter off must be POLLED with it off too, or the
# poll would answer the question differently than arm did - it would re-discover nothing, stamp
# the project missing, and declare a stop on a project arm could plainly see.
#
# The optional subjects argument is the poll's other half of the same discipline: arm records the
# command subjects it pinned, and re-discovery passes them here so only a process whose subject
# matches one of those is re-adopted. Empty means no constraint (arm-time discovery, or an older
# session record with no subjects field).
discover_project_pids() {  # <project> [--all] [<subjects>] -> space-separated pids, empty when nothing is running
  local proj=$1 all=${2:-} subjects=${3:-}
  running_processes "$all" "$subjects" | awk -F'\t' -v p="$proj" '$1 == p { print $2 }' | paste -sd' ' -
}

# The discovery rule this session was armed under, as the flag running_processes takes.
session_all_flag() {  # <session-file>
  [ "$(session_get "$1" all)" = "1" ] && printf -- '--all\n'
  return 0
}

cmd_list() {
  local all=${1:-} procs dir proj rows pids ports cmd
  [ -d "$PROJECTS" ] || die "no projects directory at $PROJECTS"
  procs=$(running_processes "$all")
  printf 'project\trunning\tpids\tports\tcommand\n'
  for dir in "$PROJECTS"/*/; do
    [ -d "$dir" ] || continue
    proj=$(basename "$dir")
    rows=$(printf '%s\n' "$procs" | awk -F'\t' -v p="$proj" '$1 == p')
    if [ -z "$rows" ]; then
      printf '%s\tno\t-\t-\t-\n' "$proj"
      continue
    fi
    pids=$(printf '%s\n' "$rows" | cut -f2 | paste -sd, -)
    ports=$(printf '%s\n' "$rows" | cut -f3 | tr ',' '\n' | grep -v '^-$' | sort -un | paste -sd, -)
    [ -n "$ports" ] || ports='-'
    cmd=$(printf '%s\n' "$rows" | head -1 | cut -f4)
    printf '%s\tyes\t%s\t%s\t%s\n' "$proj" "$pids" "$ports" "$cmd"
  done
}

# --- session files ----------------------------------------------------------

# The project name is interpolated straight into filesystem paths - the session dir, the
# check shim, the findings journal - and stop does `rm -rf` on the session dir. A name
# carrying a slash or `..` would build those paths OUTSIDE state/, so every subcommand
# validates before it builds a single path. The name comes from the captain, so this is
# not an attack surface; it is a slip that must not be able to delete the wrong directory.
valid_project_name() {  # <name>
  local proj=${1:-}
  case "$proj" in
    ''|.|..) return 1 ;;
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

require_project_name() {  # <name> -> the name, or die
  local proj=${1:-}
  valid_project_name "$proj" \
    || die "invalid project name: '$proj' (letters, digits, dot, underscore and dash only; never . or ..)"
  printf '%s\n' "$proj"
}

session_dir() { printf '%s/observe-%s\n' "$STATE" "$1"; }
session_file() { printf '%s/session\n' "$(session_dir "$1")"; }
shim_file() { printf '%s/observe-%s.check.sh\n' "$STATE" "$1"; }
# The watcher's per-check cadence stamp for this session's shim, derived through the
# contract's own owner (bin/fm-check-lib.sh) rather than re-spelled here - a name that maps
# differently, such as a project name containing a dot, made the two spellings disagree, and
# the stamp the watcher actually wrote then survived a stop. Removed with the shim, so a
# re-arm polls immediately instead of waiting out the interval a previous session spent.
shim_stamp_file() { fm_check_stamp "$STATE" "$(shim_file "$1")"; }
# Written when a session is released because the observed process is gone: its shim and
# its share of the fleet cadence are given back, while the session file and the findings
# journal stay as the record the captain re-arms from.
released_marker() { printf '%s/released\n' "$(session_dir "$1")"; }

session_get() {  # <session-file> <key>
  local file=$1 key=$2 line
  [ -f "$file" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      "$key"=*) printf '%s\n' "${line#*=}"; return 0 ;;
    esac
  done < "$file"
}

# Replace one key in the session record, in place and atomically, so a poll killed mid-write
# (the watcher's FM_CHECK_TIMEOUT) can never leave a half-written session file behind. Values
# are newline-free by construction: arm refuses a newline in any value it records, and the
# only key rewritten here is the discovered pid list.
session_set() {  # <session-file> <key> <value>
  local file=$1 key=$2 value=$3 tmp line
  tmp="$file.next"
  : > "$tmp" || return 1
  if [ -f "$file" ]; then
    while IFS= read -r line; do
      case "$line" in
        "$key"=*) continue ;;
      esac
      printf '%s\n' "$line" >> "$tmp"
    done < "$file"
  fi
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  mv "$tmp" "$file"
}

# --- arm --------------------------------------------------------------------

# A follow-style source blocks by design, so it would hold a watcher check open for its
# whole timeout, every cycle. The bounded timeout in run_source_cmd already stops that
# from strangling supervision, but a source that can never return its window is simply
# broken, so refuse it at arm time where the operator can see why. Deliberately narrow:
# it matches a follow flag on a known follow-capable command, so an unrelated -f
# (curl -sSf) is not caught.
reject_follow_source() {  # <command>
  local cmd=$1
  if printf '%s' "$cmd" | grep -Eqi '(^|[|;&[:space:]])(tail|journalctl|docker|podman|kubectl|heroku|nomad)[[:space:]]([^|;&]*[[:space:]])?(-f|-F|--follow)([[:space:]]|$)'; then
    die "refusing a follow-style source: it never returns, and observation must never block the supervision loop. Use a bounded window command instead, e.g. 'cmd:tail -n 200 <file>' or 'cmd:docker logs --since 5m <name>'."
  fi
  if printf '%s' "$cmd" | grep -Eq '(^|[|;&[:space:]])less[[:space:]]+\+F'; then
    die "refusing a follow-style source: it never returns, and observation must never block the supervision loop."
  fi
}

# Every value arm records is written as one `key=value` LINE of the session file, and
# session_get reads it back line by line. A value carrying a newline is therefore silently
# truncated at the first line, and its remainder is parsed back as a stray key - so the
# session firstmate thinks it armed is not the one the poll runs.
assert_no_newline() {  # <flag> <value>
  case "$2" in
    *$'\n'*) die "$1 must not contain a newline: it is recorded as one line of the session file, so the rest of the value would be silently dropped" ;;
  esac
}

# The ONE owner of "the expression the poll compiles to find the matched lines". The poll
# combines the two patterns, so `($anomaly)|($event)` - not either pattern alone - is what grep
# is actually handed, and arm must validate THAT. A pattern valid alone can be invalid combined:
# a trailing alternation bar is the reachable case, and a pipe-separated list is exactly how
# these patterns are written, so `--anomaly 'error|' --event 'order'` passes a per-pattern check
# while `(error|)|(order)` is an empty subexpression that a strict grep refuses to compile.
# Validating one string and compiling another is the whole class of bug; both sides build the
# string here instead.
matched_ere() {  # <anomaly> <event> -> the ERE the poll runs, empty when neither is set
  local anomaly=${1:-} event=${2:-}
  if [ -n "$anomaly" ] && [ -n "$event" ]; then
    printf '(%s)|(%s)\n' "$anomaly" "$event"
  elif [ -n "$anomaly" ]; then
    printf '%s\n' "$anomaly"
  elif [ -n "$event" ]; then
    printf '%s\n' "$event"
  fi
}

# 0 when grep can compile this ERE. Empty input, so validity is all this tests: grep exits 0 or
# 1 for a pattern it compiled, and 2 only for one it could not.
ere_compiles() {  # <ere>
  local re=${1:-} rc=0
  [ -n "$re" ] || return 0
  printf '' | grep -Eq -- "$re" 2>/dev/null || rc=$?
  [ "$rc" -le 1 ]
}

# Every pattern is handed to `grep -E` inside the poll, and an INVALID ERE makes grep exit 2
# having printed nothing. The poll wraps each grep in `|| true`, so an invalid pattern does
# not fail the check - it silently empties its result. An invalid --ignore therefore drops
# the ENTIRE window, so no anomaly and no event can ever match again and the session is
# permanently blind, with the explanation discarded along with the check's stderr. An invalid
# --anomaly or --event is the same silent no-match, narrower - and a combined pattern grep
# cannot compile leaves the anomaly and event COUNTS non-zero while the matched set is empty,
# so the wake fires with no evidence, no ledger entry, and therefore no suppression: firstmate
# is woken every cadence period forever. So a pattern grep cannot compile is refused at arm,
# where the captain sees exactly which one is bad, rather than accepted into a session that can
# never fire.
assert_valid_ere() {  # <flag> <ere>
  local flag=$1 re=$2
  ere_compiles "$re" || die "$flag is not a valid extended regular expression: $re"
}

cmd_arm() {
  local proj='' source='' anomaly=$DEFAULT_ANOMALY event='' ignore='' silence=0 maxlines=200 from_start=''
  local cadence=$DEFAULT_CADENCE all=''
  local sdir sfile shim pids subjects armrows

  proj=${1:-}
  [ -n "$proj" ] || die "arm needs a project name (see --help)"
  proj=$(require_project_name "$proj") || exit 1
  shift
  # Every value-taking flag asserts its value is THERE before shifting past it: a bare
  # `shift 2` on a trailing flag shifts nothing and returns 1, which spins this loop
  # forever on the same argument - a hang in the one component that must never block
  # the supervision loop.
  while [ $# -gt 0 ]; do
    case "$1" in
      --source|--anomaly|--event|--ignore|--silence|--cadence|--max-lines)
        [ $# -ge 2 ] || die "$1 needs a value (see --help)"
        case "$1" in
          --source) source=$2 ;;
          --anomaly) anomaly=$2 ;;
          --event) event=$2 ;;
          --ignore) ignore=$2 ;;
          --silence) silence=$2 ;;
          --cadence) cadence=$2 ;;
          --max-lines) maxlines=$2 ;;
        esac
        shift 2
        ;;
      --from-start) from_start=1; shift ;;
      --all) all=--all; shift ;;
      *) die "unknown arm option: $1" ;;
    esac
  done

  [ -d "$PROJECTS/$proj" ] || die "no project clone at projects/$proj"
  [ -n "$source" ] || die "arm needs --source file:<path> or --source 'cmd:<command>'"
  assert_no_newline --source "$source"
  case "$source" in
    file:*) [ -n "${source#file:}" ] || die "--source file: needs a path" ;;
    cmd:*)
      [ -n "${source#cmd:}" ] || die "--source cmd: needs a command"
      reject_follow_source "${source#cmd:}"
      ;;
    *) die "--source must start with file: or cmd:" ;;
  esac
  assert_no_newline --anomaly "$anomaly"
  assert_no_newline --event "$event"
  assert_no_newline --ignore "$ignore"
  assert_valid_ere --anomaly "$anomaly"
  assert_valid_ere --event "$event"
  assert_valid_ere --ignore "$ignore"
  # The poll compiles the two together, so the combined form is validated as the poll will
  # actually run it - built by the same owner, never re-spelled here.
  assert_valid_ere '--anomaly combined with --event' "$(matched_ere "$anomaly" "$event")"
  case "$silence" in ''|*[!0-9]*) die "--silence must be a whole number of seconds" ;; esac
  case "$maxlines" in ''|*[!0-9]*) die "--max-lines must be a whole number" ;; esac
  # A cap of 0 would write a payload with no evidence in it at all, and record an empty ledger
  # key, so every sweep would wake firstmate with nothing to read and no working suppression.
  [ "$maxlines" -gt 0 ] || die "--max-lines must be at least 1"
  case "$cadence" in ''|*[!0-9]*) die "--cadence must be a whole number of seconds" ;; esac
  [ "$cadence" -gt 0 ] || die "--cadence must be at least 1 second"

  "$FM_ROOT/bin/fm-guard.sh" || true

  sdir=$(session_dir "$proj")
  sfile=$(session_file "$proj")
  shim=$(shim_file "$proj")
  mkdir -p "$sdir/pending" "$DATA/observe-$proj" || die "cannot create session state under $sdir"

  # One process-table snapshot feeds both pids and subjects: two separate scans could pin a
  # pid whose subject never lands in subjects= (the process exits between scans), which would
  # later make the poll's subject filter reject that app's legitimate respawn and report a
  # false stop. running_processes emits pid (field 2) and subject (field 5) per row.
  armrows=$(running_processes "$all" | awk -F'\t' -v p="$proj" '$1 == p')
  pids=$(printf '%s\n' "$armrows" | awk -F'\t' 'NF { print $2 }' | paste -sd' ' -)
  subjects=$(printf '%s\n' "$armrows" | awk -F'\t' 'NF { print $5 }' | sort -u | paste -sd' ' -)

  # Staged and moved into place so a concurrent watcher poll on a re-arm (the previous session's
  # shim still exists) can never read a half-written record - the same discipline session_set uses.
  {
    printf 'project=%s\n' "$proj"
    printf 'projectdir=%s\n' "$PROJECTS/$proj"
    printf 'source=%s\n' "$source"
    printf 'anomaly=%s\n' "$anomaly"
    printf 'event=%s\n' "$event"
    printf 'ignore=%s\n' "$ignore"
    printf 'silence=%s\n' "$silence"
    printf 'cadence=%s\n' "$cadence"
    printf 'maxlines=%s\n' "$maxlines"
    # The discovery rule, not just its result: the poll re-discovers under exactly the rule arm
    # pinned these pids with (see discover_project_pids).
    [ "$all" = "--all" ] && printf 'all=1\n'
    printf 'pids=%s\n' "$pids"
    # The command subjects arm pinned, so re-discovery re-adopts only a process whose command
    # matches - never a bare shell or editor that happens to share the clone's cwd.
    printf 'subjects=%s\n' "$subjects"
    printf 'armed=%s\n' "$(now_epoch)"
  } > "$sfile.next"
  mv "$sfile.next" "$sfile"

  now_epoch > "$sdir/last-activity"
  # Every per-session marker is cleared here, needs-prime included: it is the only
  # marker a re-arm can INHERIT from a previous session (prime_cursor leaves it when
  # a cmd: source was unreachable at arm), and a stale one makes the next real window
  # be swallowed as a baseline - which would silently eat the very replay --from-start
  # exists to give. `released` and the repeat-suppression ledger are cleared for
  # the same reason: a re-arm is a NEW session, so a previous session's death or its
  # already-reported findings must never silence this one.
  rm -f "$sdir/reported-gone" "$sdir/reported-silence" "$sdir/reported-unreachable" \
    "$sdir/needs-prime" "$sdir/released" "$sdir/reported-lines" "$sdir/reported-lines.next" \
    "$sdir/missing-since" "$sdir/reported-bad-pattern"
  rm -f "$(shim_stamp_file "$proj")"

  # Start at the current end of the log unless asked to replay: arming must not
  # wake firstmate with a project's entire backlog of history.
  if [ -n "$from_start" ]; then
    rm -f "$sdir/cursor" "$sdir/cursor.next"
  else
    prime_cursor "$proj" "$source" "$sdir"
  fi

  # The fm-check-interval line is the check contract's rule 3 (bin/fm-watch.sh's header):
  # it is what confines this session's fast cadence to this session. The watcher sweeps at
  # the fast cadence for us and still runs every other check on its own interval.
  cat > "$shim" <<EOF
#!/usr/bin/env bash
# Auto-generated by fm-observe.sh - observation poll shim for project $proj.
# The watcher runs this each check cycle; output becomes a check: wake.
# fm-check-interval: $cadence
export FM_HOME=$(printf '%q' "$FM_HOME")
exec $(printf '%q' "$FM_ROOT/bin/fm-observe.sh") poll $(printf '%q' "$proj")
EOF
  chmod +x "$shim"

  write_cadence_knob

  printf 'armed: %s watched via %s; the watcher polls state/observe-%s.check.sh every %ss and wakes only on findings\n' \
    "$proj" "$source" "$proj" "$cadence"

  # Process-stop detection is only as good as the pids discovery found: any_pid_alive treats an
  # empty pid list as "liveness is not our signal", so a session armed with none can never report
  # that its project died. A watchdog that quietly stops watching is the exact failure this skill
  # exists to prevent, so the degraded state is stated LOUDLY here - and, because arm output is
  # transient and the session outlives it, `status` carries the same fact for the session's whole
  # life. Arming still proceeds: log findings, unreachable sources and silence all still fire, and
  # they are most of the value.
  if [ -z "$pids" ]; then
    {
      printf '\n'
      printf '!! ============================================================================ !!\n'
      printf '!! PROCESS-STOP DETECTION IS DISABLED FOR THIS SESSION                          !!\n'
      printf '!! ============================================================================ !!\n'
      printf '!! No live process was found under projects/%s, so no pid could be pinned,\n' "$proj"
      printf '!! and a process stop cannot be detected: if the project dies, this session will\n'
      printf '!! stay silent about it. Log findings, an unreachable source, and silence still\n'
      printf '!! fire as normal.\n'
      if [ "$all" = "--all" ]; then
        printf '!!\n'
        printf '!! Discovery already ran with --all, so the ignore filter is not what hid it.\n'
        printf '!! The project is most likely not running, or runs where its cwd is not visible\n'
        printf '!! (a container, or a host with neither /proc nor lsof). Start it, then re-arm.\n'
      else
        printf '!!\n'
        printf '!! REMEDY: if the project IS running, its entrypoint command is being read as a\n'
        printf '!! shell, editor or agent tool and filtered out - fm-observe.sh list --all shows\n'
        printf '!! what the filter hid. Re-arm with --all to pin it anyway. Otherwise start the\n'
        printf '!! project, then re-arm.\n'
      fi
      printf '!! ============================================================================ !!\n'
    } >&2
  fi
}

# The watcher only CALLS a check every FM_CHECK_INTERVAL, so the watcher's cadence IS the
# observation cadence. This knob is the same shape X mode uses for config/x-mode.env, and
# bin/fm-watch.sh reads it every cycle and sweeps at the fastest cadence asked for. It is
# derived from the armed sessions, never accumulated: the fastest armed session sets it,
# and disarming the last session removes it, so the fleet's default cadence returns and an
# observation session can never leave the whole fleet permanently sped up. X mode's own
# file is never read, written, or removed here - the watcher takes the faster of the two,
# so an X home keeps its 30s cadence whatever observation does.
write_cadence_knob() {
  local sfile value fastest=''
  for sfile in "$STATE"/observe-*/session; do
    [ -f "$sfile" ] || continue
    # A released session (its project's process is gone) can never fire again, so it must
    # not keep the fleet on the fast cadence; its record survives only so the captain can
    # re-arm it.
    [ -e "$(dirname "$sfile")/released" ] && continue
    value=$(session_get "$sfile" cadence)
    case "$value" in ''|*[!0-9]*) continue ;; esac
    [ "$value" -gt 0 ] || continue
    if [ -z "$fastest" ] || [ "$value" -lt "$fastest" ]; then
      fastest=$value
    fi
  done

  if [ -z "$fastest" ]; then
    rm -f "$CONFIG/observe.env"
    return 0
  fi
  mkdir -p "$CONFIG" || die "cannot create $CONFIG"
  cat > "$CONFIG/observe.env" <<EOF
# Auto-generated by fm-observe.sh - watcher cadence while a project is observed.
# Read by bin/fm-watch.sh each cycle (and safe to source): the watcher sweeps its
# *.check.sh scripts at the FASTEST cadence any knob asks for, so this never slows an
# X-mode home down. Removed by 'fm-observe.sh stop' once the last session is disarmed,
# which returns the fleet to its default cadence.
export FM_CHECK_INTERVAL=$fastest
EOF
}

prime_cursor() {  # <project> <source> <session-dir>
  local proj=$1 source=$2 sdir=$3 path out
  rm -f "$sdir/needs-prime"
  case "$source" in
    file:*)
      path=${source#file:}
      if [ -f "$path" ]; then
        wc -c < "$path" | tr -d ' ' > "$sdir/cursor"
      else
        printf '0\n' > "$sdir/cursor"
      fi
      ;;
    cmd:*)
      out=$(run_source_cmd "${source#cmd:}") || out=''
      out=$(clip_window "$out")
      if [ -n "$out" ]; then
        printf '%s\n' "$out" > "$sdir/cursor"
      else
        # The endpoint was unreachable or its buffer was momentarily empty, so the
        # current end of the log is unknown. An empty cursor would mean "nothing seen
        # yet" and flood the first poll with the whole window, defeating the guarantee
        # that arming starts at the END of the log. Defer priming instead: the first
        # poll that reads a real window adopts it as the baseline and stays silent.
        rm -f "$sdir/cursor"
        : > "$sdir/needs-prime"
      fi
      ;;
  esac
}

# --- poll -------------------------------------------------------------------

# Bounded so the watcher can never hang, and pipefail so a dead first stage fails the
# whole source: `curl ... | jq ...` against a dead server must read as unreachable, not
# as a quiet log.
run_source_cmd() {  # <shell command> -> stdout
  local cmd=$1
  if command -v timeout >/dev/null 2>&1; then
    timeout "$SOURCE_TIMEOUT" bash -o pipefail -c "$cmd" 2>/dev/null
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$SOURCE_TIMEOUT" bash -o pipefail -c "$cmd" 2>/dev/null
  else
    bash -o pipefail -c "$cmd" 2>/dev/null
  fi
}

# New lines from a file source, by byte offset. A file that shrank was truncated or
# rotated, so the cursor resets to 0 rather than reading garbage. A huge backlog is
# clipped to the last MAX_BYTES so one burst cannot blow up the payload.
#
# The window is whole lines at BOTH ends, exactly as a cmd: window is (see clip_window),
# because a mid-line fragment is indistinguishable from a real line downstream: it can match the
# anomaly pattern on a truncation artifact, hide an anomaly whose head was cut off, and enter the
# suppression ledger under a key no later full copy of that line can ever match.
#
#   HEAD: the MAX_BYTES clip lands on an arbitrary byte, so the leading fragment is DROPPED. It
#   is the middle of a line whose head is already past the byte cap and gone for good, so there
#   is nothing to wait for; the cursor advances past it and it is dropped once, not forever.
#
#   TAIL: the file simply ends mid-line, because the writer is mid-write. This is the STEADY
#   STATE, not a race: a project logging through a block-buffered redirect (`python bot.py >
#   bot.log`, the commonest file: setup) flushes on buffer boundaries, so a line is split on
#   essentially every poll. Consuming that fragment silently destroyed the line: `position 3 o`
#   read and dropped this poll, `f 2 - LIMIT BREACHED` next poll, and the constraint breach this
#   observer exists to catch matched neither. So the trailing fragment is HELD BACK - emitted by
#   nothing, and left uncommitted by staging the cursor at the last newline - and the next poll
#   reads the completed line whole.
#
# --final is the one exception, and it is why the flag exists at all: a stopped project will
# never terminate its last line, and that unterminated line is the traceback that explains the
# death - the single most valuable thing this observer can capture. Holding it back would wait
# forever for a newline no living writer is left to write, so the stop read flushes it.
#
# The new offset is staged in cursor.next, never written straight to cursor: reading a line
# must not CONSUME it, because the poll can still die before the wake that carries it is out
# (see WAKE DURABILITY in the header). commit_cursor promotes it once the wake is delivered.
read_file_source() {  # <path> <session-dir> [--final]
  local path=$1 sdir=$2 final=${3:-} offset size start window frag held=0
  rm -f "$sdir/cursor.next"
  [ -f "$path" ] || return 1
  offset=$(cat "$sdir/cursor" 2>/dev/null || printf '0')
  case "$offset" in ''|*[!0-9]*) offset=0 ;; esac
  size=$(wc -c < "$path" | tr -d ' ')
  [ "$size" -lt "$offset" ] && offset=0
  start=$offset
  if [ $((size - offset)) -gt "$MAX_BYTES" ]; then
    start=$((size - MAX_BYTES))
  fi
  if [ "$size" -gt "$start" ]; then
    # The sentinel byte survives the command substitution's trailing-newline stripping, so the
    # window is the file's bytes exactly - including whether it ends on a line boundary, which
    # is the whole question below.
    window=$(tail -c "+$((start + 1))" "$path" | head -c "$MAX_BYTES"; printf 'x')
    window=${window%x}
    if [ "$start" -ne "$offset" ]; then
      case "$window" in
        *$'\n'*) window=${window#*$'\n'} ;;
        *) window='' ;;
      esac
    fi
    if [ "$final" != "--final" ]; then
      frag=${window##*$'\n'}
      if [ -n "$frag" ]; then
        window=${window%"$frag"}
        # Byte count, not character count: the cursor is a byte offset, and ${#frag} would
        # measure a multi-byte log line in characters and leave the cursor short of the line
        # it just held back.
        held=$(printf '%s' "$frag" | wc -c | tr -d ' ')
      fi
    fi
    printf '%s' "$window"
  fi
  printf '%s\n' "$((size - held))" > "$sdir/cursor.next"
  return 0
}

# Consume the window this poll read, and ONLY once its wake is out: every exit that has
# finished with the window calls this, and a poll killed before its wake reaches firstmate
# never does - so the next poll re-reads the same lines instead of losing them. Both source
# kinds stage their next cursor the same way, so one promotion serves both.
commit_cursor() {  # <session-dir>
  local sdir=$1
  [ -f "$sdir/cursor.next" ] || return 0
  mv "$sdir/cursor.next" "$sdir/cursor"
}

# A cmd: window is bounded only by whatever the command chooses to return, so it is clipped
# to its newest MAX_BYTES exactly as a file: read is. The clip is on whole lines: the partial
# line it would otherwise leave at the head differs from the same line in the previous
# window, which would break the overlap below and re-emit one line forever.
clip_window() {  # <text> -> the newest whole lines of it, within MAX_BYTES
  local text=$1 size
  [ -n "$text" ] || return 0
  size=$(printf '%s\n' "$text" | wc -c | tr -d ' ')
  if [ "$size" -le "$MAX_BYTES" ]; then
    printf '%s\n' "$text"
    return 0
  fi
  printf '%s\n' "$text" | tail -c "$MAX_BYTES" | tail -n +2
}

# New lines from a cmd source. The command returns a rolling window: both of its ends
# move forward, so the previous window's TAIL is the new window's HEAD wherever the two
# still overlap. The cursor is therefore the previous window ITSELF - the whole clipped
# window, not a tail of it - and the new lines are whatever follows the overlap.
#
# The overlap is the LARGEST k for which the previous window's last k lines equal the new
# window's first k lines. Largest, because a shorter match is always available in a
# repetitive log and would re-emit lines already consumed; anchored at the head of the new
# window, because that is where the overlap provably is.
#
# The cursor must be the WHOLE previous window. Keeping only its last N lines silently
# capped the overlap at N, so a source whose window is longer than that - an HTTP /logs
# endpoint returning the last 1000 entries - could never match (the stored tail sits in the
# MIDDLE of the new window), resolved to an overlap of 0, and re-emitted the entire window
# as new on every single poll: a permanent duplicate storm.
#
# This is also the whole guarantee that no genuinely new line is ever dropped. A fingerprint
# of the last few lines cannot give it: in a log with repeated identical lines - the
# common case, and exactly what `--ignore heartbeat` exists for - the fingerprint matches
# in several places, and picking the wrong one silently discards everything in between.
# Anchoring on the LAST such match dropped the anomaly hidden between two identical
# heartbeat blocks: the observer went quiet on the very event it exists to catch. A line
# that differs from what was already consumed breaks the equality and forces a smaller k,
# so it always surfaces; only content-identical repeats can be collapsed, and those are
# indistinguishable by construction.
#
# k is found in ONE linear pass, not by trying every k: the overlap is the longest prefix of
# the new window that is a suffix of the previous one, which is exactly the longest border of
# "new window + sentinel + previous window" under the KMP prefix function. A quadratic scan
# would grow with the window, and this runs inside a watcher check that must never block.
#
# When k is 0 the window rolled clean past us and all of it counts as new.
read_cmd_source() {  # <command> <session-dir>
  local cmd=$1 sdir=$2 out
  rm -f "$sdir/cursor.next"
  out=$(run_source_cmd "$cmd") || return 1
  out=$(clip_window "$out")
  # An empty window says nothing about what was already consumed - an HTTP log endpoint
  # can return an empty array, a rolling buffer can be rotated out. Wiping the cursor
  # here would make the NEXT window read as entirely new and re-fire every anomaly
  # already reported. Keep the cursor we have.
  [ -n "$out" ] || return 0
  printf '%s\n' "$out" > "$sdir/cursor.next"
  # Arming could not read the log's end (see prime_cursor), so this first real window is
  # history, not news: adopt it as the baseline and emit nothing.
  if [ -e "$sdir/needs-prime" ]; then
    rm -f "$sdir/needs-prime"
    return 0
  fi
  printf '%s\n' "$out" | awk -v prevfile="$sdir/cursor" '
    function same(a, b) { return (sep[a] == 0 && sep[b] == 0 && arr[a] == arr[b]) }
    BEGIN { p = 0; while ((getline l < prevfile) > 0) prev[++p] = l; close(prevfile) }
    { lines[NR] = $0 }
    END {
      n = 0
      for (i = 1; i <= NR; i++) { arr[++n] = lines[i]; sep[n] = 0 }
      # The sentinel matches nothing, so no border may run past the new window into the
      # previous one, which bounds the overlap by both windows lengths for free.
      sep[++n] = 1
      for (i = 1; i <= p; i++) { arr[++n] = prev[i]; sep[n] = 0 }
      pi[1] = 0
      for (i = 2; i <= n; i++) {
        k = pi[i - 1]
        while (k > 0 && !same(i, k + 1)) k = pi[k]
        if (same(i, k + 1)) k++
        pi[i] = k
      }
      overlap = pi[n]
      for (i = overlap + 1; i <= NR; i++) print lines[i]
    }'
  return 0
}

report_once() {  # <marker> <line>: print a line the first time only
  local marker=$1 line=$2
  [ -e "$marker" ] && return 0
  : > "$marker"
  printf '%s\n' "$line"
}

any_pid_alive() {  # <pids>
  local pids=$1 pid
  [ -n "$pids" ] || return 0  # no recorded pids: liveness is not our signal
  for pid in $pids; do
    kill -0 "$pid" 2>/dev/null && return 0
  done
  return 1
}

# The identity of a matched line in the suppression ledger: the line with its VOLATILE NOISE
# collapsed and NOTHING else, applied identically to every matched line whatever regex matched
# it. Splitting the rule by kind - normalizing an anomaly's digits, keying an event verbatim -
# could not work, because a line is routinely BOTH ("ERROR order 8821 rejected" is a crash and
# an order event): keyed verbatim it carried its timestamp and its order id, so every occurrence
# of one crashloop looked new and woke firstmate every sweep.
#
# Volatile, so collapsed: timestamps, uuids, hex blobs, and digit runs of FOUR OR MORE digits
# (ids, epochs, sequence numbers). Semantic, so preserved: a digit run of THREE OR FEWER digits,
# the small counter a declared constraint is stated in. That boundary is the whole rule.
#
# Tabs are flattened so a key can never be confused with the ledger's own field separator.
normalize_key() {  # matched lines on stdin -> one ledger key per line, in order
  tr '\t' ' ' | sed -E \
    -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{1,2}:[0-9]{2}:[0-9]{2}([.,][0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})?/<TS>/g' \
    -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}/<DATE>/g' \
    -e 's#[0-9]{4}/[0-9]{2}/[0-9]{2}#<DATE>#g' \
    -e 's/[0-9]{1,2}:[0-9]{2}:[0-9]{2}([.,][0-9]+)?/<TIME>/g' \
    -e 's/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/<UUID>/g' \
    -e 's/(0[xX])?[0-9a-fA-F]{8,}/<HEX>/g' \
    -e 's/[0-9]{4,}/<ID>/g'
}

# "<key>\t<line>" per matched line, in window order, so the payload selection below can weigh a
# line's identity and still print the line itself. The key never contains a tab, so the first
# tab always splits the two.
keyed_matched() {  # <matched lines> -> "<key>\t<line>" per line
  local lines=$1
  [ -n "$lines" ] || return 0
  paste <(printf '%s\n' "$lines" | normalize_key) <(printf '%s\n' "$lines")
}

# The matched lines that will actually RIDE in the payload firstmate reads, capped at maxlines.
#
# The wake decision, the evidence, and the ledger must all be the same set of lines. A blind tail
# broke that: an unreported line truncated out of the evidence still made the finding look fresh,
# so firstmate was woken with a payload that did not contain the line it was woken for - and the
# line was then never recorded, so it woke again, evidence-free, forever.
#
# So the not-yet-reported lines are kept FIRST (newest first, since the newest say where the
# project has got to), and whatever room is left is filled with the newest already-reported ones
# for context. Window order is preserved on the way out. Every fresh line the cap allows is
# therefore present in the payload, and the gate below can read the selected set alone.
select_payload_lines() {  # <session-dir> <keyed lines> <maxlines> -> the keyed lines to report
  local sdir=$1 keyed=$2 keep=$3 cutoff
  [ -n "$keyed" ] || return 0
  cutoff=$(( $(now_epoch) - REPEAT_COOLDOWN ))
  printf '%s\n' "$keyed" | awk -v ledger="$sdir/reported-lines" -v cutoff="$cutoff" -v keep="$keep" '
    BEGIN {
      while ((getline rec < ledger) > 0) {
        at = rec; sub(/\t.*$/, "", at)
        key = rec; sub(/^[^\t]*\t/, "", key)
        if (at + 0 > seen[key]) seen[key] = at + 0
      }
      close(ledger)
    }
    {
      row[NR] = $0
      k = $0; sub(/\t.*$/, "", k)
      fresh[NR] = (!(k in seen) || seen[k] < cutoff)
    }
    END {
      if (NR <= keep) {
        for (i = 1; i <= NR; i++) print row[i]
        exit
      }
      n = 0
      for (i = NR; i >= 1 && n < keep; i--) if (fresh[i]) { sel[i] = 1; n++ }
      for (i = NR; i >= 1 && n < keep; i--) if (!(i in sel)) { sel[i] = 1; n++ }
      for (i = 1; i <= NR; i++) if (i in sel) print row[i]
    }'
}

# The suppression ledger, state/observe-<project>/reported-lines: one "<epoch>\t<key>" record
# per matched line firstmate has actually been woken with.
#
# The unit of identity is the LINE, not the matched SET. Hashing the whole set and comparing
# it with the last one cannot absorb a real incident: an error loop whose matched set VARIES
# between sweeps (a primary error every sweep, a secondary every other sweep) changes the
# set on every sweep, so every sweep would wake - the exact loop the suppression exists to
# absorb - and a set that shrinks back to an already-reported subset is not a new problem at
# all. A per-line ledger has neither hole.
#
# 0 when the finding carries at least one line firstmate has NOT been woken with inside the
# cooldown. A first occurrence is therefore never suppressed, and a new or changed anomaly
# always wakes; only a problem already reported and still repeating is absorbed, and only for
# a bounded window, so an incident that is still burning re-surfaces on its own.
finding_has_unreported_line() {  # <session-dir> <key set>
  local sdir=$1 norm=$2 cutoff
  cutoff=$(( $(now_epoch) - REPEAT_COOLDOWN ))
  printf '%s\n' "$norm" | awk -v ledger="$sdir/reported-lines" -v cutoff="$cutoff" '
    BEGIN {
      fresh = 0
      while ((getline rec < ledger) > 0) {
        at = rec; sub(/\t.*$/, "", at)
        key = rec; sub(/^[^\t]*\t/, "", key)
        if (at + 0 > seen[key]) seen[key] = at + 0
      }
      close(ledger)
    }
    { if (!($0 in seen) || seen[$0] < cutoff) fresh = 1 }
    END { exit(fresh ? 0 : 1) }'
}

# Mark as reported NOW exactly the lines that RIDE in the payload firstmate is about to read -
# never the whole matched set, which the payload caps at maxlines. Stamping a line that was
# truncated out of the evidence claimed firstmate had been woken with a line it never saw, so
# a later sweep carrying only that line was absorbed and it was never seen at all. Only a
# REPORTED line is stamped: an absorbed repeat never refreshes the ledger, so the cooldown runs
# from the last wake and a still-burning incident always re-surfaces on time instead of sliding
# forever.
record_reported_lines() {  # <session-dir> <key set>
  local sdir=$1 norm=$2 now
  now=$(now_epoch)
  # The lines reported now are prepended and the first record of a line wins, so the ledger
  # stays newest-first by construction and needs no sort; what falls past LEDGER_KEEP is the
  # oldest, which is exactly what a bounded ledger should forget.
  {
    printf '%s\n' "$norm" | awk -v now="$now" '{ printf "%s\t%s\n", now, $0 }'
    cat "$sdir/reported-lines" 2>/dev/null || true
  } | awk '{ key = substr($0, index($0, "\t") + 1); if (!(key in seen)) { seen[key] = 1; print } }' \
    | head -n "$LEDGER_KEEP" > "$sdir/reported-lines.next"
  mv "$sdir/reported-lines.next" "$sdir/reported-lines"
}

# Give back everything a session holds over the fleet once its project's process is gone: the
# supervision claim (the `released` marker is what drops it - fm-supervision-lib.sh skips a
# released session, so fm-guard.sh and fm-turnend-guard.sh stop demanding a live watcher), the
# poll shim (which can never fire again - the log is frozen), and this session's share of the
# fast watcher cadence. The session file and the findings journal are deliberately KEPT, so the
# captain still sees the session in `status` and can re-arm it after a restart; only the
# obligations are released, never the record.
#
# Every step is idempotent, and each step alone is safe: a poll killed part-way through leaves
# less held than before, and the caller finishes the rest. So releasing twice is normal, never
# an error - it is how a half-finished teardown is repaired.
release_session() {  # <project> <session-dir>
  local proj=$1 sdir=$2
  : > "$(released_marker "$proj")"
  rm -f "$(shim_file "$proj")" "$(shim_stamp_file "$proj")"
  write_cadence_knob
}

cmd_poll() {
  local proj=${1:-}
  [ -n "$proj" ] || die "poll needs a project name"
  proj=$(require_project_name "$proj") || exit 1
  local sdir sfile source anomaly event ignore silence maxlines pids subjects match_re
  local new window filtered anom_lines event_lines matched matched_shown n_new n_win n_anom n_event
  local payload rel ts parts summary quiet_for n_matched keyed shown_keys live gone=0 unreachable=0
  local missing_since missing_for=0 final_read=''

  sdir=$(session_dir "$proj")
  sfile=$(session_file "$proj")
  # Not armed: the session dir was removed out-of-band, so this shim can never report
  # anything again. Silence alone would leave the watcher calling a permanently dead check
  # every sweep, and would strand the fleet on this session's fast cadence with nothing left
  # for `status` to name or `stop` to reconcile. The poll is the one component guaranteed to
  # notice, so it gives back exactly what release_session gives back - the shim, its cadence
  # stamp, and this session's share of the knob - and goes quiet. Every step is idempotent.
  if [ ! -f "$sfile" ]; then
    rm -f "$(shim_file "$proj")" "$(shim_stamp_file "$proj")"
    write_cadence_knob
    exit 0
  fi

  source=$(session_get "$sfile" source)
  anomaly=$(session_get "$sfile" anomaly)
  event=$(session_get "$sfile" event)
  ignore=$(session_get "$sfile" ignore)
  silence=$(session_get "$sfile" silence)
  maxlines=$(session_get "$sfile" maxlines)
  pids=$(session_get "$sfile" pids)
  subjects=$(session_get "$sfile" subjects)
  case "$silence" in ''|*[!0-9]*) silence=0 ;; esac
  case "$maxlines" in ''|*[!0-9]*) maxlines=200 ;; esac
  # A session file written before the arm-time floor existed could still carry 0, and a payload
  # with no evidence in it is never worth a wake.
  [ "$maxlines" -gt 0 ] || maxlines=200

  # Arm refuses a pattern grep cannot compile, so this holds by construction for any session
  # armed by this version - but the poll must not TRUST that, because grep is resolved at run
  # time and a session armed against a permissive grep can be polled against a strict one, and
  # a session file can be hand-edited. A pattern that will not compile makes every grep below
  # exit 2 into a `|| true`, which silently empties its result: the session then either goes
  # permanently blind or wakes forever with no evidence and no suppression. Say so, once, rather
  # than doing either.
  match_re=$(matched_ere "$anomaly" "$event")
  if ! ere_compiles "$ignore" || ! ere_compiles "$match_re"; then
    report_once "$sdir/reported-bad-pattern" \
      "observe $proj: this session's log patterns are not a valid expression, so nothing can ever match and the session is blind; re-arm it with valid --anomaly/--event/--ignore patterns"
    exit 0
  fi

  # Whether the app stopped is decided here but REPORTED after the read below. A dying
  # process's last window - the traceback, the fatal error, the rejected order that
  # killed it - is the single most valuable thing this observer can capture, and a wake
  # that said only "process stopped" would throw exactly that evidence away. So the final
  # window is still read, and rides along in the stop payload.
  #
  # A dead recorded pid is only a SUSPICION of a stop. The project may have been restarted
  # by its own process manager and be running under new pids, in which case reporting a stop
  # would release the session and silently end observation on a live project. So the
  # suspicion is confirmed with the same generic discovery `list` uses, and live pids are
  # adopted into the session record instead. Discovery walks the process table, so it runs
  # ONLY here, on the rare all-recorded-pids-dead path - never on a healthy poll.
  #
  # Discovery coming up empty is still not the verdict, because a restart has a GAP - the old
  # process is already gone and the new one does not exist yet - that is indistinguishable
  # from a death in a single poll. So the project must stay missing for MISSING_GRACE seconds
  # before the stop is declared, and any poll that re-discovers it in the meantime clears the
  # suspicion. release_session is irreversible, so the grace window is what makes it safe.
  if ! any_pid_alive "$pids"; then
    # Under the SAME discovery rule arm pinned these pids with, never a fresh default: a session
    # armed with --all that re-discovered with the ignore filter back on would find nothing, and
    # would convict a project it can plainly see of having stopped. Constrained to the command
    # subjects arm pinned, so a respawned app (same command, new pid) is re-adopted while a bare
    # shell sitting in the clone is not - the gap --all would otherwise leave open.
    live=$(discover_project_pids "$proj" "$(session_all_flag "$sfile")" "$subjects")
    if [ -n "$live" ]; then
      session_set "$sfile" pids "$live"
      pids=$live
      rm -f "$sdir/missing-since"
    else
      missing_since=$(cat "$sdir/missing-since" 2>/dev/null || printf '')
      case "$missing_since" in
        ''|*[!0-9]*)
          missing_since=$(now_epoch)
          printf '%s\n' "$missing_since" > "$sdir/missing-since"
          ;;
      esac
      missing_for=$(( $(now_epoch) - missing_since ))
      [ "$missing_for" -ge 0 ] || missing_for=0
      [ "$missing_for" -ge "$MISSING_GRACE" ] && gone=1
    fi
  else
    rm -f "$sdir/missing-since"
  fi
  # Already reported: the log is frozen, and only a re-arm after a restart makes this session
  # meaningful again. Stay quiet rather than re-reading a dead project's log - but finish the
  # release first, because reaching this line AT ALL proves it did not finish. The stop path
  # releases the session and only then marks it terminally gone, so a poll can only be running
  # here if the shim outlived the release that should have removed it: a previous poll was
  # killed mid-teardown (FM_CHECK_TIMEOUT, a watcher restart), leaving the fleet pinned to the
  # fast check cadence and the guards demanding a live watcher for a project that is already
  # dead, with every later poll exiting here in silence and nothing left to notice. Releasing
  # is idempotent, so finishing it costs nothing and closes the window for good.
  if [ "$gone" -eq 1 ] && [ -e "$sdir/reported-gone" ]; then
    release_session "$proj" "$sdir"
    exit 0
  fi
  # Missing, but not yet for long enough to convict: the project is probably mid-restart. Say
  # nothing, and deliberately read nothing - leaving the cursor where it is keeps what may be
  # the project's FINAL window unconsumed, so the stop wake still carries the traceback that
  # explains the death instead of a poll during the restart gap having eaten it. A source that
  # is unreachable because the process is down is explained by that, so it is not a finding of
  # its own either. If the project comes back, the held window is read and triaged then.
  if [ "$gone" -eq 0 ] && [ -e "$sdir/missing-since" ]; then
    exit 0
  fi

  # The stop read is FINAL: nothing will ever terminate this project's last log line, so a
  # trailing fragment that a healthy poll rightly holds back for the next one - there is no next
  # one - is flushed here instead, or the traceback that explains the death is thrown away.
  final_read=''
  [ "$gone" -eq 1 ] && final_read='--final'
  case "$source" in
    file:*) new=$(read_file_source "${source#file:}" "$sdir" "$final_read") || unreachable=1 ;;
    cmd:*)  new=$(read_cmd_source "${source#cmd:}" "$sdir") || unreachable=1 ;;
    *) exit 0 ;;
  esac

  if [ "$unreachable" -eq 1 ]; then
    new=''
    # A stopped process explains an unreachable source, so the stop is the finding and
    # the two never double-wake; only a source that failed while the project is still
    # alive is a finding of its own.
    if [ "$gone" -eq 0 ]; then
      report_once "$sdir/reported-unreachable" \
        "observe $proj: log source unreachable ($source); the project may have stopped or changed its endpoint"
      exit 0
    fi
  else
    rm -f "$sdir/reported-unreachable"
  fi

  # Any output at all proves the project is alive, so liveness is refreshed from the RAW
  # window. Refreshing it from the FILTERED window instead would let a project that is
  # healthily emitting only --ignore'd chatter (heartbeats, health checks) look silent
  # and fire a "no log output" wake that is simply false - and --ignore heartbeat with
  # --silence is the pairing the skill recommends.
  if [ -n "$new" ]; then
    now_epoch > "$sdir/last-activity"
    rm -f "$sdir/reported-silence"
  fi

  filtered=$new
  if [ -n "$ignore" ] && [ -n "$filtered" ]; then
    filtered=$(printf '%s\n' "$filtered" | grep -Eiv -- "$ignore" || true)
  fi

  # A dying project's window is evidence, so nothing is dropped from it; a live project's
  # window is triage, so the captain's --ignore patterns apply.
  window=$filtered
  [ "$gone" -eq 1 ] && window=$new

  anom_lines=''
  event_lines=''
  matched=''
  n_new=0
  n_anom=0
  n_event=0
  n_win=0
  [ -n "$window" ] && n_win=$(printf '%s\n' "$window" | grep -c '' || true)
  if [ -n "$filtered" ]; then
    n_new=$(printf '%s\n' "$filtered" | grep -c '' || true)
    [ -n "$anomaly" ] && anom_lines=$(printf '%s\n' "$filtered" | grep -Ei -- "$anomaly" || true)
    [ -n "$event" ] && event_lines=$(printf '%s\n' "$filtered" | grep -Ei -- "$event" || true)
    [ -n "$anom_lines" ] && n_anom=$(printf '%s\n' "$anom_lines" | grep -c '' || true)
    [ -n "$event_lines" ] && n_event=$(printf '%s\n' "$event_lines" | grep -c '' || true)

    # A line can be both an anomaly and an event ("ERROR order rejected" is both), so the
    # payload lists the ordered union once rather than repeating it under each heading. The
    # expression comes from matched_ere, the same builder arm validated, so the set the wake
    # decision counts and the set the payload and the ledger carry can never diverge.
    [ -n "$match_re" ] && matched=$(printf '%s\n' "$filtered" | grep -Ei -- "$match_re" || true)
  fi

  # What will actually ride in the payload's matched section, resolved HERE, before the
  # suppression gate: the wake decision, the evidence and the ledger are then all the same set
  # of lines, so firstmate is never woken for a line the payload does not carry and never told
  # it has seen one it never saw.
  matched_shown=''
  shown_keys=''
  n_matched=0
  if [ -n "$matched" ]; then
    n_matched=$(printf '%s\n' "$matched" | grep -c '' || true)
    keyed=$(select_payload_lines "$sdir" "$(keyed_matched "$matched")" "$maxlines")
    matched_shown=$(printf '%s\n' "$keyed" | cut -f2-)
    shown_keys=$(printf '%s\n' "$keyed" | cut -f1 | sort -u)
  fi

  # Nothing to say: benign traffic, or nothing new at all. Absorbing this silently is the
  # whole point of the check contract. Silence is a finding only when the captain said
  # output was expected AND the raw window really was empty.
  if [ "$gone" -eq 0 ] && [ "$n_anom" -eq 0 ] && [ "$n_event" -eq 0 ]; then
    if [ -z "$new" ] && [ "$silence" -gt 0 ]; then
      quiet_for=$(( $(now_epoch) - $(cat "$sdir/last-activity" 2>/dev/null || now_epoch) ))
      if [ "$quiet_for" -ge "$silence" ]; then
        report_once "$sdir/reported-silence" \
          "observe $proj: no log output for ${quiet_for}s (expected activity within ${silence}s)"
      fi
    fi
    # Nothing in this window is a finding, so consuming it loses nothing: commit and move on.
    # Not committing here would re-read the same benign window forever and never advance.
    commit_cursor "$sdir"
    exit 0
  fi

  # A project stuck in an error loop matches on every sweep. Reporting it every sweep would
  # cost a full firstmate turn per cadence period, indefinitely, in precisely the situation
  # where firstmate has already dispatched or escalated. So a finding wakes only when it
  # carries a line firstmate has not already been woken with inside the cooldown. Decided
  # BEFORE the payload is written, so an absorbed repeat leaves no wake, no evidence file,
  # and no trace. The ledger itself is stamped only AFTER the wake line is printed (below).
  # A stop is never suppressed: it is reported exactly once by its own marker, and it carries
  # the final window.
  if [ "$gone" -eq 0 ] && [ -n "$matched" ]; then
    if ! finding_has_unreported_line "$sdir" "$shown_keys"; then
      # Deliberately absorbed, so this window has been dealt with and may be consumed.
      commit_cursor "$sdir"
      exit 0
    fi
  fi

  payload=''
  if [ -n "$matched" ] || { [ "$gone" -eq 1 ] && [ -n "$window" ]; }; then
    ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    payload="$sdir/pending/$(now_epoch)-$$.log"
    # BOTH sections are capped at maxlines. An uncapped matched section is unbounded on a
    # cmd: source (MAX_BYTES clips a file: read, not a command's stdout), so a burst where
    # nearly every line matches would hand firstmate an arbitrarily large payload to read
    # on exactly the wake that matters most. The matched section keeps the lines this wake is
    # actually FOR (select_payload_lines); the window keeps its tail, because the newest lines
    # are the ones that describe where the project has got to.
    # The wake still fires if the payload cannot be written (a full or unwritable state dir):
    # a finding firstmate never hears about is strictly worse than one it hears about with no
    # evidence file, so the pointer is dropped from the summary rather than the wake.
    {
      printf '# observe %s - %s\n' "$proj" "$ts"
      printf '# source: %s\n' "$source"
      [ "$gone" -eq 1 ] && printf '# process: stopped (pid %s no longer running, and no live process has been found under projects/%s for %ss); this is its FINAL log window\n' "${pids// /,}" "$proj" "$missing_for"
      printf '# new lines: %s (anomalies %s, events %s)\n' "$n_new" "$n_anom" "$n_event"
      if [ "$n_matched" -gt "$maxlines" ]; then
        printf '\n## matched (%s of %s; truncated, not-yet-reported lines kept first)\n' "$maxlines" "$n_matched"
      else
        printf '\n## matched\n'
      fi
      [ -n "$matched_shown" ] && printf '%s\n' "$matched_shown"
      printf '\n## window (capped at %s lines)\n' "$maxlines"
      [ -n "$window" ] && printf '%s\n' "$window" | tail -n "$maxlines"
    } 2>/dev/null > "$payload"
    if [ -s "$payload" ]; then
      prune_pending "$sdir"
    else
      rm -f "$payload"
      payload=''
    fi
  fi

  parts=''
  [ "$n_anom" -gt 0 ] && parts="$n_anom anomalies"
  if [ "$n_event" -gt 0 ]; then
    [ -n "$parts" ] && parts="$parts, "
    parts="$parts$n_event events"
  fi
  rel=${payload#"$FM_HOME"/}

  # The stop and its final window are ONE wake line, per the check contract, and reported
  # once - never on every subsequent poll. Reporting it is also the moment the session
  # SELF-RELEASES: the log is frozen, so the shim can never fire again, and leaving it
  # armed would keep the whole fleet on the fast check cadence and keep demanding a live
  # watcher (fm-guard.sh, fm-turnend-guard.sh) for a session that is already over -
  # forever, unless firstmate remembered to run stop by hand. The session record and the
  # findings journal survive, so a re-arm after a restart is one command.
  #
  # The ORDER here is what makes that safe against a poll killed part-way through it. The wake
  # goes out first, because nothing else can recover it: releasing before printing would remove
  # the very shim a later poll would need to re-report the stop, and the captain would never
  # hear that the project died. Then the fleet-visible obligations go back - the shim, the fast
  # cadence, the supervision claim - and only THEN is the session marked terminally gone. Marking
  # it gone first left a poll that died in between with a session that was armed but permanently
  # silent: reported-gone made every later poll exit early, while the shim, the sped-up sweep and
  # the watcher demand all outlived the project. Marking it last means a poll killed anywhere in
  # this sequence leaves a state the next poll FINISHES, at worst re-reporting the stop.
  if [ "$gone" -eq 1 ]; then
    summary="observe $proj: process stopped (pid ${pids// /,} no longer running, and no live process has been found under projects/$proj for ${missing_for}s); log is frozen, re-arm after a restart"
    if [ -n "$payload" ]; then
      summary="$summary; final log window (${n_win} lines"
      [ -n "$parts" ] && summary="$summary, $parts"
      summary="$summary) -> $rel"
    else
      summary="$summary; no final log output was readable"
    fi
    printf '%s\n' "$summary"
    commit_cursor "$sdir"
    release_session "$proj" "$sdir"
    : > "$sdir/reported-gone"
    exit 0
  fi

  if [ -n "$payload" ]; then
    summary="observe $proj: $parts in $n_new new log lines -> $rel"
  else
    summary="observe $proj: $parts in $n_new new log lines (evidence payload could not be written under $sdir/pending)"
  fi
  printf '%s\n' "$summary"

  # Both of the things that CONSUME this finding happen only now, AFTER the wake line firstmate
  # is woken by has actually been printed. Stamping the ledger first claimed firstmate had been
  # woken with these lines while the poll could still die before printing - the watcher's
  # FM_CHECK_TIMEOUT kill, or a payload that could not be written - and the finding then stayed
  # absorbed for the whole cooldown with no wake ever having happened. Committing the cursor
  # first was worse: the lines were consumed from the log window, so no later poll could
  # recover them at all, and a one-shot finding was lost outright. Doing both last fails the
  # other way: at worst one duplicate wake, never a silently swallowed finding.
  if [ -n "$shown_keys" ]; then
    record_reported_lines "$sdir" "$shown_keys"
  fi
  commit_cursor "$sdir"
}

# Keep the pending dir bounded; firstmate deletes what it has read, and a forgotten
# payload must never grow unbounded. Names are <epoch>-<pid>.log, so a plain sort is
# oldest-first.
prune_pending() {  # <session-dir>
  local sdir=$1 old
  find "$sdir/pending" -maxdepth 1 -type f -name '*.log' 2>/dev/null | sort \
    | awk -v keep="$PENDING_KEEP" '{ a[NR] = $0 } END { for (i = 1; i <= NR - keep; i++) print a[i] }' \
    | while IFS= read -r old; do rm -f "$old"; done
}

# --- status / stop ----------------------------------------------------------

cmd_status() {
  local want=${1:-} sfile proj source pending armed cadence state pids npids stopdet found=0
  [ -n "$want" ] && { want=$(require_project_name "$want") || exit 1; }
  for sfile in "$STATE"/observe-*/session; do
    [ -f "$sfile" ] || continue
    proj=$(session_get "$sfile" project)
    [ -n "$want" ] && [ "$want" != "$proj" ] && continue
    found=1
    source=$(session_get "$sfile" source)
    armed=$(session_get "$sfile" armed)
    cadence=$(session_get "$sfile" cadence)
    [ -n "$cadence" ] || cadence=$DEFAULT_CADENCE
    # A released session is kept only as a record: its project's process is gone, so it no
    # longer polls, no longer holds the fleet cadence, and no longer demands a watcher.
    state=armed
    [ -e "$(dirname "$sfile")/released" ] && state='released (process stopped; re-arm to resume)'
    # A session that pinned no pid can never report that its project died (see the arm banner),
    # and arm's warning scrolls away while the session lives on. So the degraded state is a
    # standing field here, not a one-off message: a watchdog that has stopped watching must be
    # visible in the one command that says what is being watched.
    pids=$(session_get "$sfile" pids)
    if [ -n "$pids" ]; then
      npids=$(printf '%s\n' "$pids" | wc -w | tr -d ' ')
      stopdet="on ($npids pid$([ "$npids" = 1 ] || printf 's'))"
    else
      stopdet='DISABLED (no pid pinned; re-arm, with --all if the process is being filtered out)'
    fi
    pending=$(find "$(dirname "$sfile")/pending" -type f 2>/dev/null | grep -c '' || true)
    printf '%s\tstate=%s\tsource=%s\tcadence=%ss\tstop-detection=%s\tarmed=%s\tpending=%s\n' \
      "$proj" "$state" "$source" "$cadence" "$stopdet" "$armed" "$pending"
  done
  [ "$found" -eq 1 ] || printf 'no observation sessions armed\n'
}

cmd_stop() {
  local proj=${1:-} sdir shim
  [ -n "$proj" ] || die "stop needs a project name"
  proj=$(require_project_name "$proj") || exit 1
  sdir=$(session_dir "$proj")
  shim=$(shim_file "$proj")
  # The cadence knob lives in config/ (durable) while the session it is derived from
  # lives in state/ (volatile runtime signals). A session dir that disappeared without
  # going through stop would therefore strand the whole fleet - merge polls included -
  # on the fast cadence with no supported command to release it: stop refused before it
  # ever reached the knob, and status reports no sessions. So reconcile the knob to what
  # is ACTUALLY armed before refusing; the refusal itself still stands, because the
  # session the captain named is not there.
  if [ ! -e "$sdir" ] && [ ! -e "$shim" ]; then
    write_cadence_knob
    die "no observation session armed for $proj (watcher cadence reconciled to the sessions still armed)"
  fi
  rm -f "$shim" "$(shim_stamp_file "$proj")"
  rm -rf "$sdir"
  # Recomputed from what is still armed, so the fast cadence is bounded to the life of the
  # session: disarming the last one restores the fleet's default check cadence (merge polls
  # included) rather than leaving every check sped up forever.
  write_cadence_knob
  if [ -f "$CONFIG/observe.env" ]; then
    printf 'stopped: %s is no longer observed; findings journal kept at data/observe-%s/ (another session still holds the faster watcher cadence)\n' "$proj" "$proj"
  else
    printf 'stopped: %s is no longer observed; findings journal kept at data/observe-%s/; the fleet default watcher cadence is restored\n' "$proj" "$proj"
  fi
}

# --- dispatch ---------------------------------------------------------------

case "${1:-}" in
  list) shift; cmd_list "${1:-}" ;;
  arm) shift; cmd_arm "$@" ;;
  poll) shift; cmd_poll "$@" ;;
  status) shift; cmd_status "${1:-}" ;;
  stop) shift; cmd_stop "${1:-}" ;;
  -h|--help|help|'') usage ;;
  *) die "unknown subcommand: $1 (see --help)" ;;
esac
