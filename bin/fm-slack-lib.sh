#!/usr/bin/env bash
# Shared configuration and state helpers for the Slack relay client.
#
# The Slack relay is opt-in exactly like X mode: a user drops Slack credentials
# into the firstmate home's gitignored .env and the feature turns itself on.
# Until then every entrypoint is a hard no-op, so a home that never configures
# Slack behaves exactly as it does today.
#
# This file is sourced, never executed. It sources bin/fm-x-lib.sh for the
# private-artifact and .env primitives (fmx_env_get, fmx_private_artifact_*,
# fmx_single_link_file_mode_valid). Those helpers are generic atomic-write and
# key-read plumbing that X mode happens to own today; reusing them keeps one
# tested implementation of the security-sensitive write path instead of a second
# copy that can drift.
#
# It defines:
#   fmslack_load_config        - resolve FM_SLACK_TOKEN, FM_SLACK_WEBHOOK,
#                                FM_SLACK_CHANNEL, FM_SLACK_APP_TOKEN,
#                                FM_SLACK_API, and FM_SLACK_DRY (env wins over .env)
#   fmslack_configured         - true when some outbound transport is available
#   fmslack_auth_header_file   - write the bot bearer header to a 0600 temp file
#   fmslack_key_valid <key>    - validate a decision key as a safe path slug
#   fmslack_context_prune <state>            - drop context records past the window
#   fmslack_context_set <state> <key> <json> - persist one durable context record
#   fmslack_context_get <state> <key>        - read one durable context record
#   fmslack_context_clear <state> <key>      - drop one durable context record
# Callers must have FM_HOME set before calling fmslack_load_config.

# shellcheck source=bin/fm-x-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-x-lib.sh"

# Resolve the Slack relay settings. An explicit environment variable always wins
# over the .env file, mirroring X mode, so direct client invocations and tests can
# override without touching the home's credentials file.
#
# FM_SLACK_DRY is "1" when FM_SLACK_DRY_RUN is truthy (anything other than
# unset/empty/0/false/no/off), and "" otherwise: preview mode, where the client
# composes the Slack payload but records it instead of posting.
fmslack_load_config() {
  local env_file="${FM_SLACK_ENV_FILE:-$FM_HOME/.env}" dry
  if [ -n "${SLACK_BOT_TOKEN+x}" ]; then
    FM_SLACK_TOKEN=${SLACK_BOT_TOKEN-}
  else
    FM_SLACK_TOKEN=$(fmx_env_get SLACK_BOT_TOKEN "$env_file")
  fi
  if [ -n "${SLACK_WEBHOOK_URL+x}" ]; then
    FM_SLACK_WEBHOOK=${SLACK_WEBHOOK_URL-}
  else
    FM_SLACK_WEBHOOK=$(fmx_env_get SLACK_WEBHOOK_URL "$env_file")
  fi
  # shellcheck disable=SC2034 # FM_SLACK_CHANNEL is read by callers after sourcing.
  if [ -n "${SLACK_DECISION_CHANNEL+x}" ]; then
    FM_SLACK_CHANNEL=${SLACK_DECISION_CHANNEL-}
  else
    FM_SLACK_CHANNEL=$(fmx_env_get SLACK_DECISION_CHANNEL "$env_file")
  fi
  # Read but unused by the outbound poster: the app-level token gates the inbound
  # Socket Mode listener, and resolving it here keeps one owner of .env reads.
  # shellcheck disable=SC2034 # FM_SLACK_APP_TOKEN is read by the inbound listener.
  if [ -n "${SLACK_APP_TOKEN+x}" ]; then
    FM_SLACK_APP_TOKEN=${SLACK_APP_TOKEN-}
  else
    FM_SLACK_APP_TOKEN=$(fmx_env_get SLACK_APP_TOKEN "$env_file")
  fi
  if [ -n "${FM_SLACK_API_URL+x}" ]; then
    FM_SLACK_API=${FM_SLACK_API_URL-}
  else
    FM_SLACK_API=$(fmx_env_get FM_SLACK_API_URL "$env_file")
  fi
  [ -n "$FM_SLACK_API" ] || FM_SLACK_API="https://slack.com/api"
  FM_SLACK_API=${FM_SLACK_API%/}
  if [ -n "${FM_SLACK_DRY_RUN+x}" ]; then
    dry=${FM_SLACK_DRY_RUN-}
  else
    dry=$(fmx_env_get FM_SLACK_DRY_RUN "$env_file")
  fi
  # shellcheck disable=SC2034 # FM_SLACK_DRY is read by callers after sourcing.
  case "$(printf '%s' "$dry" | tr '[:upper:]' '[:lower:]')" in
    ''|0|false|no|off) FM_SLACK_DRY="" ;;
    *) FM_SLACK_DRY=1 ;;
  esac
}

# True when this home has any outbound Slack transport configured. A home with
# neither a bot token nor a webhook is opted out, and every entrypoint stays a
# silent no-op. Requires fmslack_load_config to have run.
fmslack_configured() {
  [ -n "${FM_SLACK_TOKEN:-}" ] || [ -n "${FM_SLACK_WEBHOOK:-}" ]
}

# Write "Authorization: Bearer <bot token>" to a 0600 temp file and print its
# path, so the token never appears in argv where another local process could read
# it from the process table. Callers remove the file.
fmslack_auth_header_file() {
  local file
  case "${FM_SLACK_TOKEN:-}" in
    '') return 1 ;;
    *$'\n'*|*$'\r'*) return 1 ;;
  esac
  file=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-slack-auth.XXXXXX") || return 1
  chmod 600 "$file" 2>/dev/null || { rm -f "$file"; return 1; }
  printf 'Authorization: Bearer %s\n' "$FM_SLACK_TOKEN" > "$file" || { rm -f "$file"; return 1; }
  printf '%s\n' "$file"
}

# A decision key names a state file and rides inside a Block Kit action_id, so it
# is restricted to a safe slug that can never escape state/slack-context/ or
# break the "<key>:<option>" action encoding the inbound path parses.
fmslack_key_valid() {
  case "${1-}" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  [ "${#1}" -le 96 ]
}

# --- durable decision context (state/slack-context/<key>.json) ---------------
#
# One record per posted decision, holding the channel and message timestamp the
# inbound path needs to route an answer back to the right parked decision, plus
# the option set the answer is validated against. Records are volatile runtime
# state and are pruned on the same bounded window as X mode's request context, so
# an unanswered decision cannot accumulate forever.

# Remove context records older than FM_SLACK_CONTEXT_MAX_AGE_SECS (default seven
# days), plus any record that lost its private single-link identity. Best-effort:
# always succeeds so a prune failure never fails the caller's real work.
fmslack_context_prune() {
  local state=$1 dir now max_age file recorded_at age dir_device
  dir="$state/slack-context"
  dir_device=$(fmx_private_artifact_dir_device "$dir" 2>/dev/null) || return 0
  now=${FM_SLACK_NOW_OVERRIDE:-$(date +%s)}
  case "$now" in
    ''|*[!0-9]*) return 0 ;;
  esac
  [ "${#now}" -le 18 ] || return 0
  max_age=${FM_SLACK_CONTEXT_MAX_AGE_SECS:-604800}
  case "$max_age" in
    ''|*[!0-9]*) max_age=604800 ;;
  esac
  [ "${#max_age}" -le 18 ] || max_age=604800
  while IFS= read -r -d '' file; do
    if ! fmx_single_link_file_mode_valid "$file" 600 "$dir_device"; then
      rm -f -- "$file" 2>/dev/null || true
      continue
    fi
    if ! recorded_at=$(fmx_context_registry_recorded_at "$file" "$now"); then
      rm -f -- "$file" 2>/dev/null || true
      continue
    fi
    age=$((10#$now - 10#$recorded_at))
    if [ "$age" -gt "$max_age" ]; then
      rm -f -- "$file" 2>/dev/null || true
    fi
  done < <(find "$dir" -type f -name '*.json' -print0 2>/dev/null)
  return 0
}

# fmslack_context_set <state> <key> <record-json>: persist the durable decision
# context atomically. The record is written verbatim, so its shape stays owned by
# the caller that knows the decision; this helper owns only key validation,
# retention, and the atomic private write. Returns non-zero on an invalid key or
# a write failure.
fmslack_context_set() {
  local state=$1 key=$2 record=$3 dir dir_device file
  fmslack_key_valid "$key" || return 1
  [ -n "$record" ] || return 1
  dir="$state/slack-context"
  dir_device=$(fmx_private_artifact_dir_prepare "$dir") || return 1
  file="$dir/$key.json"
  if { [ -e "$file" ] || [ -L "$file" ]; } \
    && ! fmx_single_link_file_mode_valid "$file" 600 "$dir_device"; then
    return 1
  fi
  fmslack_context_prune "$state"
  printf '%s\n' "$record" | fmx_private_artifact_publish_stdin "$dir" "$key.json" 600
}

# fmslack_context_get <state> <key>: print the durable decision context, or
# nothing (and succeed) when no valid record exists, so callers treat empty
# output as "no parked decision".
fmslack_context_get() {
  local state=$1 key=$2
  fmslack_key_valid "$key" || return 0
  fmx_private_artifact_file_valid "$state/slack-context" "$key.json" 600 || return 0
  jq -c '.' "$state/slack-context/$key.json" 2>/dev/null || return 0
}

# fmslack_context_clear <state> <key>: drop the durable record once its decision
# is answered or abandoned. Idempotent and best-effort.
fmslack_context_clear() {
  local state=$1 key=$2
  fmslack_key_valid "$key" || return 0
  [ -d "$state/slack-context" ] && [ ! -L "$state/slack-context" ] || return 0
  rm -f "$state/slack-context/$key.json" 2>/dev/null || true
  return 0
}
