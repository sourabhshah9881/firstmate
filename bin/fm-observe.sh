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
#   file:<path>   tail a log file by byte offset; survives truncation and rotation
#   cmd:<shell>   stdout of a bounded shell command is the recent log window; the cursor
#                 is the PREVIOUS window, and the new lines are whatever follows the two
#                 windows' overlap, so an overlapping window re-emits nothing and a line
#                 hidden between repeated identical lines is never dropped (read_cmd_source
#                 owns the reconciliation). This covers HTTP log endpoints, e.g.
#                 cmd:curl -sS --max-time 5 http://127.0.0.1:5000/api/logs | jq -r '.logs[]?'
#
# WHAT COUNTS AS NOTEWORTHY (cheap bash triage; firstmate does the judging):
#   - anomaly regex matched (default covers error/exception/traceback/fatal/panic)
#   - event regex matched (opt-in: the lines whose BEHAVIOR firstmate must judge
#     against the project's declared constraints, e.g. order/position lines)
#   - the log source went unreachable, or every recorded pid died (the app stopped)
#   - silence past --silence seconds, when output was expected
# Everything else is absorbed silently, as is a repeat of a finding already reported (see
# the fingerprint below). Matching is case-insensitive ERE.
#
# On a wake, the full new window is stashed at state/observe-<project>/pending/<ts>.log
# and the one printed line points at it, so the wake reason stays compact and firstmate
# reads the evidence only when it is actually woken. Both sections of that payload are
# capped at --max-lines, so an incident that matches on nearly every line cannot blow up
# the very wake that matters most.
#
# A project stuck in an error loop emits a fresh matching line every sweep, and each wake
# costs a full firstmate turn. So a finding is fingerprinted (its matched lines, with
# digits normalized away so timestamps and counters do not defeat the comparison): an
# UNCHANGED finding wakes once and is then absorbed until it changes or
# FM_OBSERVE_REPEAT_COOLDOWN seconds have passed. A new or changed finding always wakes,
# and a first occurrence is never suppressed. That is what makes the skill's "dispatch
# once, then absorb the repeats until it lands" mechanical rather than a hope.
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

SOURCE_TIMEOUT=${FM_OBSERVE_SOURCE_TIMEOUT:-10}
MAX_BYTES=${FM_OBSERVE_MAX_BYTES:-262144}
PENDING_KEEP=${FM_OBSERVE_PENDING_KEEP:-20}
# Lines of the previous cmd-source window kept as the cursor. It is the whole window (not
# a short fingerprint) because reconciling two rolling windows needs the overlap, not a
# marker: see read_cmd_source.
CURSOR_KEEP=${FM_OBSERVE_CURSOR_LINES:-500}
# Seconds an UNCHANGED finding stays absorbed after it has woken firstmate once.
REPEAT_COOLDOWN=${FM_OBSERVE_REPEAT_COOLDOWN:-900}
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
      --anomaly <ere>    lines that mean something broke
                         (default: error|exception|traceback|fatal|panic|...)
      --event <ere>      lines whose behavior firstmate must judge against the
                         project's declared constraints (default: none)
      --ignore <ere>     lines to drop before triage (default: none)
      --silence <secs>   wake if the log goes quiet this long (default: 0 = off)
      --cadence <secs>   how often the watcher samples the log while this session
                         is armed (default: 30; the fleet default is 300). Written
                         to config/observe.env and released by stop.
      --max-lines <n>    cap on the stashed window (default: 200)
      --from-start       replay existing log content instead of starting at the
                         current end of the log (default: start at the end)

  fm-observe.sh poll <project>
      Sample the log. Prints ONE line iff firstmate should wake, nothing otherwise.
      This is the body of the generated check shim; the watcher calls it. A repeat
      of a finding already reported is absorbed until it changes or its cooldown
      (FM_OBSERVE_REPEAT_COOLDOWN, default 900s) elapses. Once the observed process
      is confirmed gone, the stop is reported once and the session releases itself:
      the shim and the fast watcher cadence go back, and only its record remains.

  fm-observe.sh status [<project>]
      Show sessions, their state (armed, or released after the project stopped),
      their source, and pending finding payloads.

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
# Emits "pid<TAB>cwd<TAB>command" for every process whose cwd is readable. Uses
# /proc where available (Linux/WSL) and falls back to lsof (macOS/BSD). Prints
# nothing when neither is available, which reads as "nothing running" rather than
# an error, so discovery degrades quietly.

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
  local d pid cwd cmd
  if [ -d /proc ] && [ -r /proc/self/cwd ]; then
    for d in /proc/[0-9]*; do
      pid=${d#/proc/}
      cwd=$(readlink "$d/cwd" 2>/dev/null) || continue
      [ -n "$cwd" ] || continue
      cmd=$(tr '\0' ' ' < "$d/cmdline" 2>/dev/null | sed 's/[[:space:]]*$//')
      [ -n "$cmd" ] || cmd=$(tr -d '\n' < "$d/comm" 2>/dev/null)
      [ -n "$cmd" ] || continue
      printf '%s\t%s\t%s\n' "$pid" "$cwd" "$cmd"
    done
    return 0
  fi
  command -v lsof >/dev/null 2>&1 || return 0
  lsof -a -d cwd -F pn 2>/dev/null | awk '
    /^p/ { pid = substr($0, 2); next }
    /^n/ { if (pid != "") printf "%s\t%s\n", pid, substr($0, 2) }
  ' | while IFS=$'\t' read -r pid cwd; do
    cmd=$(ps -o args= -p "$pid" 2>/dev/null | sed 's/[[:space:]]*$//')
    [ -n "$cmd" ] || continue
    printf '%s\t%s\t%s\n' "$pid" "$cwd" "$cmd"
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

project_of_cwd() {  # <cwd> -> project name, or empty when not under projects/
  local cwd=$1 rest
  case "$cwd" in
    "$PROJECTS"/*) rest=${cwd#"$PROJECTS"/}; printf '%s\n' "${rest%%/*}" ;;
    *) : ;;
  esac
}

is_ignored_comm() {  # <command line> -> 0 when it is not evidence of a running app
  local cmd=$1 argv0 base
  argv0=${cmd%% *}
  base=${argv0##*/}
  # A login shell sets argv[0] to "-zsh"/"-bash". Without stripping that dash, a captain's
  # own terminal sitting in a clone reads as a running app, which is how this filter is
  # most likely to lie.
  base=${base#-}
  printf '%s' "$base" | grep -Eqi "^($IGNORE_COMMS)$"
}

# Emits "project<TAB>pid<TAB>ports<TAB>command" for every live project process.
running_processes() {  # [--all]
  local all=${1:-}
  local ancestry ports_all pid cwd cmd proj ports
  ancestry=$(self_ancestry)
  ports_all=$(port_table)
  while IFS=$'\t' read -r pid cwd cmd; do
    [ -n "$pid" ] || continue
    proj=$(project_of_cwd "$cwd")
    [ -n "$proj" ] || continue
    printf '%s\n' "$ancestry" | grep -qx "$pid" && continue
    if [ "$all" != "--all" ] && is_ignored_comm "$cmd"; then
      continue
    fi
    ports=$(printf '%s\n' "$ports_all" | awk -F'\t' -v p="$pid" '$1 == p { print $2 }' | sort -un | paste -sd, - 2>/dev/null)
    [ -n "$ports" ] || ports='-'
    printf '%s\t%s\t%s\t%s\n' "$proj" "$pid" "$ports" "$cmd"
  done < <(proc_table)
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
# The watcher's per-check cadence stamp for this session's shim (bin/fm-watch.sh
# check_stamp). Removed with the shim, so a re-arm polls immediately instead of waiting
# out the interval a previous session already spent.
shim_stamp_file() { printf '%s/.last-check-observe-%s_check_sh\n' "$STATE" "$1"; }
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

cmd_arm() {
  local proj='' source='' anomaly=$DEFAULT_ANOMALY event='' ignore='' silence=0 maxlines=200 from_start=''
  local cadence=$DEFAULT_CADENCE
  local sdir sfile shim pids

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
      *) die "unknown arm option: $1" ;;
    esac
  done

  [ -d "$PROJECTS/$proj" ] || die "no project clone at projects/$proj"
  [ -n "$source" ] || die "arm needs --source file:<path> or --source 'cmd:<command>'"
  case "$source" in
    file:*) : ;;
    cmd:*) reject_follow_source "${source#cmd:}" ;;
    *) die "--source must start with file: or cmd:" ;;
  esac
  case "$silence" in ''|*[!0-9]*) die "--silence must be a whole number of seconds" ;; esac
  case "$maxlines" in ''|*[!0-9]*) die "--max-lines must be a whole number" ;; esac
  case "$cadence" in ''|*[!0-9]*) die "--cadence must be a whole number of seconds" ;; esac
  [ "$cadence" -gt 0 ] || die "--cadence must be at least 1 second"

  "$FM_ROOT/bin/fm-guard.sh" || true

  sdir=$(session_dir "$proj")
  sfile=$(session_file "$proj")
  shim=$(shim_file "$proj")
  mkdir -p "$sdir/pending" "$DATA/observe-$proj" || die "cannot create session state under $sdir"

  pids=$(running_processes | awk -F'\t' -v p="$proj" '$1 == p { print $2 }' | paste -sd' ' -)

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
    printf 'pids=%s\n' "$pids"
    printf 'armed=%s\n' "$(now_epoch)"
  } > "$sfile"

  now_epoch > "$sdir/last-activity"
  # Every per-session marker is cleared here, needs-prime included: it is the only
  # marker a re-arm can INHERIT from a previous session (prime_cursor leaves it when
  # a cmd: source was unreachable at arm), and a stale one makes the next real window
  # be swallowed as a baseline - which would silently eat the very replay --from-start
  # exists to give. `released` and the repeat-suppression fingerprint are cleared for
  # the same reason: a re-arm is a NEW session, so a previous session's death or its
  # already-reported finding must never silence this one.
  rm -f "$sdir/reported-gone" "$sdir/reported-silence" "$sdir/reported-unreachable" \
    "$sdir/needs-prime" "$sdir/released" "$sdir/last-finding" "$sdir/last-finding-at"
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

  # Process-stop detection is only as good as the pids discovery found. A project started
  # through a wrapper, running in a container, or on a host with neither /proc nor lsof
  # yields none - and then a stopped project can never be reported. Say so, rather than
  # letting the captain believe a finding kind is armed when it is not.
  if [ -z "$pids" ]; then
    printf 'warning: no live process found under projects/%s, so a process stop cannot be detected for this session; log findings, unreachable sources, and silence still fire. Start the project, then re-arm to pick up its pids.\n' \
      "$proj" >&2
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
      if [ -n "$out" ]; then
        printf '%s\n' "$out" | tail -n "$CURSOR_KEEP" > "$sdir/cursor"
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
read_file_source() {  # <path> <session-dir>
  local path=$1 sdir=$2 offset size start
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
    tail -c "+$((start + 1))" "$path" | head -c "$MAX_BYTES"
  fi
  printf '%s\n' "$size" > "$sdir/cursor"
  return 0
}

# New lines from a cmd source. The command returns a rolling window: both of its ends
# move forward, so the previous window's TAIL is the new window's HEAD wherever the two
# still overlap. The cursor is therefore the previous window itself (its last CURSOR_KEEP
# lines), and the new lines are whatever follows the overlap.
#
# The overlap is the LARGEST k for which the previous window's last k lines equal the new
# window's first k lines. Largest, because a shorter match is always available in a
# repetitive log and would re-emit lines already consumed; anchored at the head of the new
# window, because that is where the overlap provably is.
#
# This is the whole guarantee that no genuinely new line is ever dropped. A fingerprint
# of the last few lines cannot give it: in a log with repeated identical lines - the
# common case, and exactly what `--ignore heartbeat` exists for - the fingerprint matches
# in several places, and picking the wrong one silently discards everything in between.
# Anchoring on the LAST such match dropped the anomaly hidden between two identical
# heartbeat blocks: the observer went quiet on the very event it exists to catch. A line
# that differs from what was already consumed breaks the equality and forces a smaller k,
# so it always surfaces; only content-identical repeats can be collapsed, and those are
# indistinguishable by construction.
#
# When k is 0 the window rolled clean past us and all of it counts as new.
read_cmd_source() {  # <command> <session-dir>
  local cmd=$1 sdir=$2 out
  rm -f "$sdir/cursor.next"
  out=$(run_source_cmd "$cmd") || return 1
  # An empty window says nothing about what was already consumed - an HTTP log endpoint
  # can return an empty array, a rolling buffer can be rotated out. Wiping the cursor
  # here would make the NEXT window read as entirely new and re-fire every anomaly
  # already reported. Keep the cursor we have.
  [ -n "$out" ] || return 0
  printf '%s\n' "$out" | tail -n "$CURSOR_KEEP" > "$sdir/cursor.next"
  # Arming could not read the log's end (see prime_cursor), so this first real window is
  # history, not news: adopt it as the baseline and emit nothing.
  if [ -e "$sdir/needs-prime" ]; then
    rm -f "$sdir/needs-prime"
    return 0
  fi
  printf '%s\n' "$out" | awk -v prevfile="$sdir/cursor" '
    BEGIN { p = 0; while ((getline l < prevfile) > 0) prev[++p] = l }
    { lines[NR] = $0 }
    END {
      max = (p < NR ? p : NR)
      overlap = 0
      for (k = max; k >= 1; k--) {
        ok = 1
        for (j = 1; j <= k; j++) if (prev[p - k + j] != lines[j]) { ok = 0; break }
        if (ok) { overlap = k; break }
      }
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

hash_stdin() {
  if command -v md5sum >/dev/null 2>&1; then
    md5sum | cut -d' ' -f1
  elif command -v md5 >/dev/null 2>&1; then
    md5 -q
  else
    cksum | cut -d' ' -f1
  fi
}

# The identity of a finding: its matched lines as a SET, with digits normalized away so a
# timestamp, a counter, or an order id cannot make the same recurring problem look new on
# every sweep. Two polls that report the same problem hash the same; one new distinct
# error line changes the set, so it hashes differently and always wakes.
finding_fingerprint() {  # <matched lines>
  printf '%s\n' "$1" | sed 's/[0-9][0-9]*/N/g' | sort -u | hash_stdin
}

# 0 when this finding is the same one already reported and its cooldown has not elapsed.
# Never true for a first occurrence, and never true for a finding whose matched set has
# changed: the wake is only ever suppressed for a problem firstmate has already seen and
# acted on (the skill's "dispatch once, then absorb the repeats until it lands"), and only
# for a bounded window, so an incident that is still burning re-surfaces on its own.
finding_is_suppressed() {  # <session-dir> <fingerprint>
  local sdir=$1 fp=$2 seen at age
  seen=$(cat "$sdir/last-finding" 2>/dev/null || true)
  [ -n "$seen" ] && [ "$seen" = "$fp" ] || return 1
  at=$(cat "$sdir/last-finding-at" 2>/dev/null || true)
  case "$at" in ''|*[!0-9]*) return 1 ;; esac
  age=$(( $(now_epoch) - at ))
  [ "$age" -lt "$REPEAT_COOLDOWN" ]
}

# Give back everything a session holds over the fleet once its project's process is gone:
# the poll shim (which can never fire again - the log is frozen) and this session's share
# of the fast watcher cadence. The session file and the findings journal are deliberately
# KEPT, so the captain still sees the session in `status` and can re-arm it after a
# restart; only the obligations are released, never the record.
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
  local sdir sfile source anomaly event ignore silence maxlines pids
  local new window filtered anom_lines event_lines matched n_new n_win n_anom n_event
  local payload rel ts parts summary quiet_for fingerprint n_matched gone=0 unreachable=0

  sdir=$(session_dir "$proj")
  sfile=$(session_file "$proj")
  [ -f "$sfile" ] || exit 0  # not armed: silence, so a stale shim is harmless

  source=$(session_get "$sfile" source)
  anomaly=$(session_get "$sfile" anomaly)
  event=$(session_get "$sfile" event)
  ignore=$(session_get "$sfile" ignore)
  silence=$(session_get "$sfile" silence)
  maxlines=$(session_get "$sfile" maxlines)
  pids=$(session_get "$sfile" pids)
  case "$silence" in ''|*[!0-9]*) silence=0 ;; esac
  case "$maxlines" in ''|*[!0-9]*) maxlines=200 ;; esac

  # Whether the app stopped is decided here but REPORTED after the read below. A dying
  # process's last window - the traceback, the fatal error, the rejected order that
  # killed it - is the single most valuable thing this observer can capture, and a wake
  # that said only "process stopped" would throw exactly that evidence away. So the final
  # window is still read, and rides along in the stop payload.
  any_pid_alive "$pids" || gone=1
  # Already reported: the log is frozen, and only a re-arm after a restart makes this
  # session meaningful again. Stay quiet rather than re-reading a dead project's log.
  if [ "$gone" -eq 1 ] && [ -e "$sdir/reported-gone" ]; then
    exit 0
  fi

  case "$source" in
    file:*) new=$(read_file_source "${source#file:}" "$sdir") || unreachable=1 ;;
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
    [ -f "$sdir/cursor.next" ] && mv "$sdir/cursor.next" "$sdir/cursor"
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
    # payload lists the ordered union once rather than repeating it under each heading.
    if [ -n "$anomaly" ] && [ -n "$event" ]; then
      matched=$(printf '%s\n' "$filtered" | grep -Ei -- "($anomaly)|($event)" || true)
    elif [ -n "$anomaly" ]; then
      matched=$anom_lines
    elif [ -n "$event" ]; then
      matched=$event_lines
    fi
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
    exit 0
  fi

  # A project stuck in an error loop matches on every sweep. Reporting it every sweep would
  # cost a full firstmate turn per cadence period, indefinitely, in precisely the situation
  # where firstmate has already dispatched or escalated. Decided BEFORE the payload is
  # written, so an absorbed repeat leaves no wake, no evidence file, and no trace. A stop is
  # never suppressed: it is reported exactly once by its own marker, and it carries the
  # final window.
  if [ "$gone" -eq 0 ] && [ -n "$matched" ]; then
    fingerprint=$(finding_fingerprint "$matched")
    if finding_is_suppressed "$sdir" "$fingerprint"; then
      exit 0
    fi
    printf '%s\n' "$fingerprint" > "$sdir/last-finding"
    now_epoch > "$sdir/last-finding-at"
  fi

  payload=''
  if [ -n "$matched" ] || { [ "$gone" -eq 1 ] && [ -n "$window" ]; }; then
    ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    payload="$sdir/pending/$(now_epoch)-$$.log"
    # BOTH sections are capped at maxlines. An uncapped matched section is unbounded on a
    # cmd: source (MAX_BYTES clips a file: read, not a command's stdout), so a burst where
    # nearly every line matches would hand firstmate an arbitrarily large payload to read
    # on exactly the wake that matters most. The tail is kept, because the newest lines are
    # the ones that describe where the project has got to.
    {
      printf '# observe %s - %s\n' "$proj" "$ts"
      printf '# source: %s\n' "$source"
      [ "$gone" -eq 1 ] && printf '# process: stopped (pid %s no longer running); this is its FINAL log window\n' "${pids// /,}"
      [ "$gone" -eq 1 ] && [ "$unreachable" -eq 1 ] && printf '# note: the log source was also unreachable on this read\n'
      printf '# new lines: %s (anomalies %s, events %s)\n' "$n_new" "$n_anom" "$n_event"
      n_matched=0
      [ -n "$matched" ] && n_matched=$(printf '%s\n' "$matched" | grep -c '' || true)
      if [ "$n_matched" -gt "$maxlines" ]; then
        printf '\n## matched (last %s of %s; truncated)\n' "$maxlines" "$n_matched"
      else
        printf '\n## matched\n'
      fi
      [ -n "$matched" ] && printf '%s\n' "$matched" | tail -n "$maxlines"
      printf '\n## window (capped at %s lines)\n' "$maxlines"
      [ -n "$window" ] && printf '%s\n' "$window" | tail -n "$maxlines"
    } > "$payload"
    prune_pending "$sdir"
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
  if [ "$gone" -eq 1 ]; then
    summary="observe $proj: process stopped (pid ${pids// /,} no longer running); log is frozen, re-arm after a restart"
    if [ -n "$payload" ]; then
      summary="$summary; final log window (${n_win} lines"
      [ -n "$parts" ] && summary="$summary, $parts"
      summary="$summary) -> $rel"
    else
      summary="$summary; no final log output was readable"
    fi
    report_once "$sdir/reported-gone" "$summary"
    release_session "$proj" "$sdir"
    exit 0
  fi

  summary="observe $proj: $parts in $n_new new log lines -> $rel"
  printf '%s\n' "$summary"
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
  local want=${1:-} sfile proj source pending armed cadence state found=0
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
    pending=$(find "$(dirname "$sfile")/pending" -type f 2>/dev/null | grep -c '' || true)
    printf '%s\tstate=%s\tsource=%s\tcadence=%ss\tarmed=%s\tpending=%s\n' \
      "$proj" "$state" "$source" "$cadence" "$armed" "$pending"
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
