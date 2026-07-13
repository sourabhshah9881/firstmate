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
# empty fleet, exactly like X mode.
#
# A `cmd:` source is bounded by FM_OBSERVE_SOURCE_TIMEOUT (default 10s) so even a
# misconfigured source can never strangle the watcher; `arm` additionally refuses
# follow-style sources (tail -f, journalctl --follow, docker/kubectl logs -f), which
# would block by design.
#
# SOURCES:
#   file:<path>   tail a log file by byte offset; survives truncation and rotation
#   cmd:<shell>   stdout of a bounded shell command is the recent log window; the
#                 cursor is the last lines already seen, so an overlapping window
#                 re-emits nothing. This covers HTTP log endpoints, e.g.
#                 cmd:curl -sS --max-time 5 http://127.0.0.1:5000/api/logs | jq -r '.logs[]?'
#
# WHAT COUNTS AS NOTEWORTHY (cheap bash triage; firstmate does the judging):
#   - anomaly regex matched (default covers error/exception/traceback/fatal/panic)
#   - event regex matched (opt-in: the lines whose BEHAVIOR firstmate must judge
#     against the project's declared constraints, e.g. order/position lines)
#   - the log source went unreachable, or every recorded pid died (the app stopped)
#   - silence past --silence seconds, when output was expected
# Everything else is absorbed silently. Matching is case-insensitive ERE.
#
# On a wake, the full new window is stashed at state/observe-<project>/pending/<ts>.log
# and the one printed line points at it, so the wake reason stays compact and firstmate
# reads the evidence only when it is actually woken.
#
# This script only ever READS a project. It never writes to one, and never starts,
# stops, or restarts a project's process (AGENTS.md prime directive #1).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="$FM_HOME/data"
PROJECTS="$FM_HOME/projects"

SOURCE_TIMEOUT=${FM_OBSERVE_SOURCE_TIMEOUT:-10}
MAX_BYTES=${FM_OBSERVE_MAX_BYTES:-262144}
PENDING_KEEP=${FM_OBSERVE_PENDING_KEEP:-20}
CURSOR_BLOCK=3  # lines of tail kept as the cmd-source cursor fingerprint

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
      --max-lines <n>    cap on the stashed window (default: 200)
      --from-start       replay existing log content instead of starting at the
                         current end of the log (default: start at the end)

  fm-observe.sh poll <project>
      Sample the log. Prints ONE line iff firstmate should wake, nothing otherwise.
      This is the body of the generated check shim; the watcher calls it.

  fm-observe.sh status [<project>]
      Show armed sessions, their source, and pending finding payloads.

  fm-observe.sh stop <project>
      Disarm: remove the check shim and the session's runtime state. The findings
      journal under data/observe-<project>/ is kept.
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

session_dir() { printf '%s/observe-%s\n' "$STATE" "$1"; }
session_file() { printf '%s/session\n' "$(session_dir "$1")"; }
shim_file() { printf '%s/observe-%s.check.sh\n' "$STATE" "$1"; }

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
  local sdir sfile shim pids

  proj=${1:-}
  [ -n "$proj" ] || die "arm needs a project name (see --help)"
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --source) source=${2:-}; shift 2 ;;
      --anomaly) anomaly=${2:-}; shift 2 ;;
      --event) event=${2:-}; shift 2 ;;
      --ignore) ignore=${2:-}; shift 2 ;;
      --silence) silence=${2:-0}; shift 2 ;;
      --max-lines) maxlines=${2:-200}; shift 2 ;;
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
  case "$silence" in *[!0-9]*) die "--silence must be a whole number of seconds" ;; esac
  case "$maxlines" in ''|*[!0-9]*) die "--max-lines must be a whole number" ;; esac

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
    printf 'maxlines=%s\n' "$maxlines"
    printf 'pids=%s\n' "$pids"
    printf 'armed=%s\n' "$(now_epoch)"
  } > "$sfile"

  now_epoch > "$sdir/last-activity"
  rm -f "$sdir/reported-gone" "$sdir/reported-silence" "$sdir/reported-unreachable"

  # Start at the current end of the log unless asked to replay: arming must not
  # wake firstmate with a project's entire backlog of history.
  if [ -n "$from_start" ]; then
    rm -f "$sdir/cursor"
  else
    prime_cursor "$proj" "$source" "$sdir"
  fi

  cat > "$shim" <<EOF
#!/usr/bin/env bash
# Auto-generated by fm-observe.sh - observation poll shim for project $proj.
# The watcher runs this each check cycle; output becomes a check: wake.
export FM_HOME=$(printf '%q' "$FM_HOME")
exec $(printf '%q' "$FM_ROOT/bin/fm-observe.sh") poll $(printf '%q' "$proj")
EOF
  chmod +x "$shim"

  printf 'armed: %s watched via %s; the watcher polls state/observe-%s.check.sh and wakes only on findings\n' \
    "$proj" "$source" "$proj"
}

prime_cursor() {  # <project> <source> <session-dir>
  local proj=$1 source=$2 sdir=$3 path out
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
        printf '%s\n' "$out" | tail -n "$CURSOR_BLOCK" > "$sdir/cursor"
      else
        : > "$sdir/cursor"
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

# New lines from a cmd source. The command returns a rolling window that overlaps
# what we already saw, so the cursor is the last CURSOR_BLOCK lines: everything after
# their last occurrence in the new window is new. When the block is not found the
# window rolled past us and the whole window counts as new.
read_cmd_source() {  # <command> <session-dir>
  local cmd=$1 sdir=$2 out
  out=$(run_source_cmd "$cmd") || return 1
  [ -n "$out" ] || { : > "$sdir/cursor.next"; return 0; }
  printf '%s\n' "$out" | tail -n "$CURSOR_BLOCK" > "$sdir/cursor.next"
  printf '%s\n' "$out" | awk -v blockfile="$sdir/cursor" '
    BEGIN { n = 0; while ((getline l < blockfile) > 0) block[++n] = l }
    { lines[NR] = $0 }
    END {
      start = 0
      if (n > 0 && NR >= n) {
        for (i = NR; i >= n; i--) {
          ok = 1
          for (j = 1; j <= n; j++) if (lines[i - n + j] != block[j]) { ok = 0; break }
          if (ok) { start = i; break }
        }
      }
      for (i = start + 1; i <= NR; i++) print lines[i]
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

cmd_poll() {
  local proj=${1:-}
  [ -n "$proj" ] || die "poll needs a project name"
  local sdir sfile source anomaly event ignore silence maxlines pids
  local new filtered anom_lines event_lines matched n_new n_anom n_event
  local payload rel ts parts summary quiet_for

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

  # The app stopped. Report once and stay quiet: its log is frozen, and only a
  # re-arm after a restart makes the session meaningful again.
  if ! any_pid_alive "$pids"; then
    report_once "$sdir/reported-gone" \
      "observe $proj: process stopped (pid ${pids// /,} no longer running); log is frozen, re-arm after a restart"
    exit 0
  fi

  case "$source" in
    file:*) new=$(read_file_source "${source#file:}" "$sdir") || new='__UNREACHABLE__' ;;
    cmd:*)  new=$(read_cmd_source "${source#cmd:}" "$sdir") || new='__UNREACHABLE__' ;;
    *) exit 0 ;;
  esac

  if [ "$new" = '__UNREACHABLE__' ]; then
    report_once "$sdir/reported-unreachable" \
      "observe $proj: log source unreachable ($source); the project may have stopped or changed its endpoint"
    exit 0
  fi
  rm -f "$sdir/reported-unreachable"
  [ -f "$sdir/cursor.next" ] && mv "$sdir/cursor.next" "$sdir/cursor"

  filtered=$new
  if [ -n "$ignore" ] && [ -n "$filtered" ]; then
    filtered=$(printf '%s\n' "$filtered" | grep -Eiv -- "$ignore" || true)
  fi

  if [ -z "$filtered" ]; then
    # Nothing new. Silence is only a finding when the captain said output was expected.
    if [ "$silence" -gt 0 ]; then
      quiet_for=$(( $(now_epoch) - $(cat "$sdir/last-activity" 2>/dev/null || now_epoch) ))
      if [ "$quiet_for" -ge "$silence" ]; then
        report_once "$sdir/reported-silence" \
          "observe $proj: no log output for ${quiet_for}s (expected activity within ${silence}s)"
      fi
    fi
    exit 0
  fi

  now_epoch > "$sdir/last-activity"
  rm -f "$sdir/reported-silence"

  anom_lines=''
  event_lines=''
  [ -n "$anomaly" ] && anom_lines=$(printf '%s\n' "$filtered" | grep -Ei -- "$anomaly" || true)
  [ -n "$event" ] && event_lines=$(printf '%s\n' "$filtered" | grep -Ei -- "$event" || true)

  n_new=$(printf '%s\n' "$filtered" | grep -c '' || true)
  n_anom=0
  n_event=0
  [ -n "$anom_lines" ] && n_anom=$(printf '%s\n' "$anom_lines" | grep -c '' || true)
  [ -n "$event_lines" ] && n_event=$(printf '%s\n' "$event_lines" | grep -c '' || true)

  # A line can be both an anomaly and an event ("ERROR order rejected" is both), so the
  # payload lists the ordered union once rather than repeating it under each heading.
  matched=''
  if [ -n "$anomaly" ] && [ -n "$event" ]; then
    matched=$(printf '%s\n' "$filtered" | grep -Ei -- "($anomaly)|($event)" || true)
  elif [ -n "$anomaly" ]; then
    matched=$anom_lines
  elif [ -n "$event" ]; then
    matched=$event_lines
  fi

  # Benign traffic: the whole point of the check contract. Absorb silently.
  if [ "$n_anom" -eq 0 ] && [ "$n_event" -eq 0 ]; then
    exit 0
  fi

  ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  payload="$sdir/pending/$(now_epoch)-$$.log"
  {
    printf '# observe %s - %s\n' "$proj" "$ts"
    printf '# source: %s\n' "$source"
    printf '# new lines: %s (anomalies %s, events %s)\n' "$n_new" "$n_anom" "$n_event"
    printf '\n## matched\n'
    [ -n "$matched" ] && printf '%s\n' "$matched"
    printf '\n## window (capped at %s lines)\n' "$maxlines"
    printf '%s\n' "$filtered" | tail -n "$maxlines"
  } > "$payload"

  # Keep the pending dir bounded; firstmate deletes what it has read, and a
  # forgotten payload must never grow unbounded. Names are <epoch>-<pid>.log, so a
  # plain sort is oldest-first.
  find "$sdir/pending" -maxdepth 1 -type f -name '*.log' 2>/dev/null | sort \
    | awk -v keep="$PENDING_KEEP" '{ a[NR] = $0 } END { for (i = 1; i <= NR - keep; i++) print a[i] }' \
    | while IFS= read -r old; do rm -f "$old"; done

  parts=''
  [ "$n_anom" -gt 0 ] && parts="$n_anom anomalies"
  if [ "$n_event" -gt 0 ]; then
    [ -n "$parts" ] && parts="$parts, "
    parts="$parts$n_event events"
  fi
  rel=${payload#"$FM_HOME"/}
  summary="observe $proj: $parts in $n_new new log lines -> $rel"
  printf '%s\n' "$summary"
}

# --- status / stop ----------------------------------------------------------

cmd_status() {
  local want=${1:-} sfile proj source pending armed found=0
  for sfile in "$STATE"/observe-*/session; do
    [ -f "$sfile" ] || continue
    proj=$(session_get "$sfile" project)
    [ -n "$want" ] && [ "$want" != "$proj" ] && continue
    found=1
    source=$(session_get "$sfile" source)
    armed=$(session_get "$sfile" armed)
    pending=$(find "$(dirname "$sfile")/pending" -type f 2>/dev/null | grep -c '' || true)
    printf '%s\tsource=%s\tarmed=%s\tpending=%s\n' "$proj" "$source" "$armed" "$pending"
  done
  [ "$found" -eq 1 ] || printf 'no observation sessions armed\n'
}

cmd_stop() {
  local proj=${1:-} sdir shim
  [ -n "$proj" ] || die "stop needs a project name"
  sdir=$(session_dir "$proj")
  shim=$(shim_file "$proj")
  [ -e "$sdir" ] || [ -e "$shim" ] || die "no observation session armed for $proj"
  rm -f "$shim"
  rm -rf "$sdir"
  printf 'stopped: %s is no longer observed; findings journal kept at data/observe-%s/\n' "$proj" "$proj"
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
