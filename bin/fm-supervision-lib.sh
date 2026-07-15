# shellcheck shell=bash
# Shared "supervision missing" predicate.
# Usage: . bin/fm-supervision-lib.sh
#
# True exactly when a firstmate home has work that needs supervision but no
# watcher has a fresh liveness beacon (state/.last-watcher-beat, touched every
# poll cycle, within the grace window). bin/fm-guard.sh uses this grace-based
# warning predicate directly; bin/fm-turnend-guard.sh uses the status fields here
# for its banner but performs its end-of-turn block decision with the live watcher
# lock check in bin/fm-wake-lib.sh.
#
# Work that needs supervision is NOT just in-flight tasks. An armed observation
# session (bin/fm-observe.sh) has no state/<id>.meta, but its poll shim only ever
# runs from the watcher's check sweep - so with no watcher it silently stops
# observing while config/observe.env keeps the whole fleet on its fast cadence.
# It therefore counts here exactly like an in-flight task, which is what makes
# AGENTS.md's "a reason to keep the watcher armed even with no fleet work" true.

# Portable mtime; Linux stat lacks -f, macOS stat lacks -c.
fm_sup_stat_mtime() {
  if [ "$(uname)" = Darwin ]; then
    stat -f %m "$1" 2>/dev/null
  else
    stat -c %Y "$1" 2>/dev/null
  fi
}

# fm_supervision_status <state-dir> [grace-seconds]
# Populates, for the state dir at $1:
#   FM_SUP_IN_FLIGHT      count of state/*.meta (in-flight tasks)
#   FM_SUP_OBSERVING      count of LIVE armed observation sessions (state/observe-*/session
#                         without a `released` marker)
#   FM_SUP_SUPERVISED     FM_SUP_IN_FLIGHT + FM_SUP_OBSERVING: everything that needs
#                         a live watcher
#   FM_SUP_WATCHER_FRESH  true/false - a watcher beacon within the grace window
#   FM_SUP_BEACON_DESC    human-readable beacon age, for banners ("never" if absent)
#   FM_SUP_QUEUE_PENDING  true/false - state/.wake-queue has unread records
# grace-seconds defaults to $FM_GUARD_GRACE, then 300, matching fm-guard.sh.
# Always returns 0; callers read the vars, or use fm_supervision_unhealthy below.
fm_supervision_status() {
  local state=$1 grace=${2:-${FM_GUARD_GRACE:-300}} meta session beat m age
  FM_SUP_IN_FLIGHT=0
  FM_SUP_OBSERVING=0
  FM_SUP_SUPERVISED=0
  FM_SUP_WATCHER_FRESH=false
  FM_SUP_BEACON_DESC=never
  FM_SUP_QUEUE_PENDING=false

  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    FM_SUP_IN_FLIGHT=$((FM_SUP_IN_FLIGHT + 1))
  done

  for session in "$state"/observe-*/session; do
    [ -f "$session" ] || continue
    # A session whose observed process is confirmed gone releases itself (its poll shim and
    # its share of the watcher cadence are given back by bin/fm-observe.sh) and keeps only
    # its record for a re-arm. It has no shim left to run, so it is no longer work a watcher
    # must cover, and counting it would keep the guards demanding a watcher forever.
    [ -e "${session%/session}/released" ] && continue
    FM_SUP_OBSERVING=$((FM_SUP_OBSERVING + 1))
  done

  # shellcheck disable=SC2034 # Read by callers (fm-guard.sh, fm-turnend-guard.sh).
  FM_SUP_SUPERVISED=$((FM_SUP_IN_FLIGHT + FM_SUP_OBSERVING))

  beat="$state/.last-watcher-beat"
  if [ -e "$beat" ]; then
    m=$(fm_sup_stat_mtime "$beat")
    if [ -n "$m" ]; then
      age=$(( $(date +%s) - m ))
      FM_SUP_BEACON_DESC="${age}s ago"
      [ "$age" -lt "$grace" ] && FM_SUP_WATCHER_FRESH=true
    else
      # shellcheck disable=SC2034 # Read by callers (fm-guard.sh) after sourcing.
      FM_SUP_BEACON_DESC=unknown
    fi
  fi

  # shellcheck disable=SC2034 # Read by callers (fm-guard.sh) after sourcing.
  [ -s "$state/.wake-queue" ] && FM_SUP_QUEUE_PENDING=true
  return 0
}

# fm_supervision_unhealthy <state-dir> [grace-seconds]
# Exit 0 (true) exactly in the dangerous state: supervised work exists (an
# in-flight task or an armed observation session) and no watcher has a fresh
# beacon. Exit 1 (false) otherwise, including a home with nothing to supervise.
fm_supervision_unhealthy() {
  fm_supervision_status "$@"
  [ "$FM_SUP_SUPERVISED" -gt 0 ] && [ "$FM_SUP_WATCHER_FRESH" = false ]
}
