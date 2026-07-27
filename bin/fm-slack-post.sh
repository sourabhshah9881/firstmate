#!/usr/bin/env bash
# Post a captain-facing decision or a milestone outcome to Slack.
#
# Usage: fm-slack-post.sh --decision <key> --class <routine|hold> --text <question>
#        fm-slack-post.sh --decision <key> --class routine --option a:Ship --option b:Hold --text-file <path>
#        fm-slack-post.sh --outcome --text <line> [--link <url>]
#
# Inert by default: a HARD no-op (exit 0, no output) unless this home's gitignored
# .env carries SLACK_BOT_TOKEN or SLACK_WEBHOOK_URL. A home that never configures
# Slack behaves exactly as it does today, so wiring this into the escalation path
# is safe for every existing fleet member.
#
# CONSENT BOUNDARY. --class is required for a decision and is not a label: it
# decides whether Slack can answer at all.
#   routine  reversible, routine decisions - options render as clickable buttons,
#            and a durable context record lets the inbound path route the click
#            back to the parked decision.
#   hold     PR merges and destructive, irreversible, or security-sensitive
#            choices - the message posts for visibility with NO buttons and an
#            explicit trusted-channel confirmation note, so a Slack click can
#            never deliver an answer firstmate would then apply.
# There is no default. An omitted or unrecognized class is a usage error, so a
# caller cannot land in the answerable class by forgetting the flag.
#
# Transport, in order: SLACK_BOT_TOKEN plus SLACK_DECISION_CHANNEL posts through
# chat.postMessage and learns the message timestamp the inbound path needs to
# thread an answer; SLACK_WEBHOOK_URL alone posts the same blocks but Slack
# returns no timestamp, so a decision posted that way is visible-only and prints
# a warning. Configure a bot token before relying on Slack answers.
#
# Text is taken from --text or --text-file (with "-" for stdin). The file and
# stdin forms exist so a caller never has to inline long or quote-heavy text into
# a shell command.
#
# A --decision post records state/slack-context/<key>.json:
#   {key, kind, class, question, project, options, channel, message_ts, recorded_at}
# That record is the durable link between a decision key and its Slack message.
#
# Preview / dry-run: with FM_SLACK_DRY_RUN set truthy, nothing is posted. The
# would-be API body is recorded to state/slack-outbox/<key>.json with an
# "endpoint" marker, a "DRY RUN" summary is printed to stderr, and the exit is 0.
# Dry-run needs neither credentials nor curl, only jq.
#
# Config (home .env, FM_SLACK_ENV_FILE, or env): SLACK_BOT_TOKEN,
# SLACK_WEBHOOK_URL, SLACK_DECISION_CHANNEL, FM_SLACK_API_URL (default
# https://slack.com/api), FM_SLACK_DRY_RUN. Environment values win over .env.
#
# Exit codes: 0 posted, previewed, or inert; 2 usage error; 3 missing dependency
# or incomplete configuration; 4 the post did not land.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-slack-lib.sh
. "$SCRIPT_DIR/fm-slack-lib.sh"

# Slack's own block limits; exceeding them is rejected by the API, so the client
# trims instead of posting something Slack will refuse.
SECTION_TEXT_MAX=2800
BUTTON_TEXT_MAX=75
BUTTON_MAX=10

TMP_FILES=()
# shellcheck disable=SC2329 # Registered by the EXIT trap below.
cleanup_tmp_files() {
  if [ "${#TMP_FILES[@]}" -gt 0 ]; then
    rm -f "${TMP_FILES[@]}"
  fi
}
trap cleanup_tmp_files EXIT

make_tmp_file() {
  local var_name=$1 file
  file=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-slack-post.XXXXXX") || return 1
  TMP_FILES+=("$file")
  printf -v "$var_name" '%s' "$file"
}

usage() {
  echo "usage: fm-slack-post.sh --decision <key> --class <routine|hold> [--option <id>:<label>]... [--recommend <id>] [--project <name>] [--note <text>] --text <question>|--text-file <path>" >&2
  echo "       fm-slack-post.sh --outcome [--link <url>] [--project <name>] --text <line>|--text-file <path>" >&2
}

help() {
  cat <<'EOF'
usage: fm-slack-post.sh --decision <key> --class <routine|hold> [options] --text <question>
       fm-slack-post.sh --outcome [--link <url>] [--project <name>] --text <line>

Post a captain-facing decision or a milestone outcome to Slack. Silent no-op when
this home has no Slack credentials in .env.

Modes:
  --decision <key>   Post a decision keyed by <key>; records state/slack-context/<key>.json.
  --outcome          Post a plain outcome or artifact link; records nothing.

Decision options:
  --class <routine|hold>  REQUIRED. routine renders answerable buttons; hold posts
                          for visibility only, with no buttons, for PR merges and
                          destructive, irreversible, or security-sensitive choices.
  --option <id>:<label>   Repeatable choice, mirroring one AskUserQuestion option.
  --recommend <id>        Mark that option's button as the recommended one.
  --note <text>           One extra context line, e.g. a short recommendation.

Shared options:
  --project <name>   Name the project the message is about.
  --link <url>       Append a link (outcome mode); use the full https URL for a PR.
  --text <text>      Message body.
  --text-file <path> Read the body from a file, or from stdin with "-".
  --help             Print this usage.

Exit codes: 0 posted, previewed, or inert; 2 usage; 3 missing dependency or
incomplete configuration; 4 the post did not land.
EOF
}

MODE=
KEY=
CLASS=
PROJECT=
NOTE=
LINK=
RECOMMEND=
TEXT=
TEXT_FILE=
TEXT_SET=
OPT_IDS=()
OPT_LABELS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) help; exit 0 ;;
    --decision)
      [ $# -ge 2 ] || { usage; exit 2; }
      MODE=decision; KEY=$2; shift 2 ;;
    --outcome) MODE=outcome; shift ;;
    --class)
      [ $# -ge 2 ] || { usage; exit 2; }
      CLASS=$2; shift 2 ;;
    --option)
      [ $# -ge 2 ] || { usage; exit 2; }
      case "$2" in
        *:*) ;;
        *) echo "fm-slack-post: --option needs <id>:<label>: $2" >&2; exit 2 ;;
      esac
      OPT_IDS+=("${2%%:*}")
      OPT_LABELS+=("${2#*:}")
      shift 2 ;;
    --recommend)
      [ $# -ge 2 ] || { usage; exit 2; }
      RECOMMEND=$2; shift 2 ;;
    --project)
      [ $# -ge 2 ] || { usage; exit 2; }
      PROJECT=$2; shift 2 ;;
    --note)
      [ $# -ge 2 ] || { usage; exit 2; }
      NOTE=$2; shift 2 ;;
    --link)
      [ $# -ge 2 ] || { usage; exit 2; }
      LINK=$2; shift 2 ;;
    --text)
      [ $# -ge 2 ] || { usage; exit 2; }
      TEXT=$2; TEXT_SET=1; shift 2 ;;
    --text-file)
      [ $# -ge 2 ] || { usage; exit 2; }
      TEXT_FILE=$2; TEXT_SET=1; shift 2 ;;
    *) usage; exit 2 ;;
  esac
done

[ -n "$MODE" ] || { usage; exit 2; }
[ -n "$TEXT_SET" ] || { usage; exit 2; }

if [ -n "$TEXT_FILE" ]; then
  if [ "$TEXT_FILE" = - ]; then
    TEXT=$(cat) || { echo "fm-slack-post: cannot read text from stdin" >&2; exit 2; }
  else
    [ -r "$TEXT_FILE" ] || { echo "fm-slack-post: cannot read text file: $TEXT_FILE" >&2; exit 2; }
    TEXT=$(cat -- "$TEXT_FILE") || { echo "fm-slack-post: cannot read text file: $TEXT_FILE" >&2; exit 2; }
  fi
fi
[ -n "$TEXT" ] || { echo "fm-slack-post: message text is empty" >&2; exit 2; }

if [ "$MODE" = decision ]; then
  fmslack_key_valid "$KEY" || {
    echo "fm-slack-post: --decision key must be a short [A-Za-z0-9._-] slug: $KEY" >&2
    exit 2
  }
  case "$CLASS" in
    routine|hold) ;;
    '') echo "fm-slack-post: --class <routine|hold> is required for a decision" >&2; exit 2 ;;
    *) echo "fm-slack-post: unknown --class: $CLASS" >&2; exit 2 ;;
  esac
  for id in ${OPT_IDS+"${OPT_IDS[@]}"}; do
    fmslack_key_valid "$id" || {
      echo "fm-slack-post: --option id must be a short [A-Za-z0-9._-] slug: $id" >&2
      exit 2
    }
  done
  if [ -n "$RECOMMEND" ]; then
    found=
    for id in ${OPT_IDS+"${OPT_IDS[@]}"}; do
      [ "$id" = "$RECOMMEND" ] && found=1
    done
    [ -n "$found" ] || {
      echo "fm-slack-post: --recommend names no declared option: $RECOMMEND" >&2
      exit 2
    }
  fi
else
  [ -z "$CLASS" ] || { echo "fm-slack-post: --class applies only to --decision" >&2; exit 2; }
  [ "${#OPT_IDS[@]}" = 0 ] || { echo "fm-slack-post: --option applies only to --decision" >&2; exit 2; }
  KEY=outcome
fi

fmslack_load_config

# Off means off: with no credentials and no preview requested, this is the hard
# no-op that makes wiring Slack into the escalation path safe for every home.
if ! fmslack_configured && [ -z "$FM_SLACK_DRY" ]; then
  exit 0
fi

command -v jq >/dev/null 2>&1 || { echo "fm-slack-post: jq not found" >&2; exit 3; }

OPTIONS_JSON='[]'
if [ "${#OPT_IDS[@]}" -gt 0 ]; then
  OPTIONS_JSON=$(
    for i in "${!OPT_IDS[@]}"; do
      jq -cn --arg id "${OPT_IDS[$i]}" --arg label "${OPT_LABELS[$i]}" '{id:$id,label:$label}'
    done | jq -sc '.'
  ) || { echo "fm-slack-post: cannot encode options" >&2; exit 3; }
fi

# Build the Block Kit body. The buttons block is emitted only for a routine
# decision: this jq is where the consent boundary becomes structural rather than
# a rule someone has to remember, because a hold decision has no answerable
# element in the message at all.
make_tmp_file SLACK_PAYLOAD || { echo "fm-slack-post: cannot create payload file" >&2; exit 3; }
if ! jq -cn \
  --arg mode "$MODE" \
  --arg key "$KEY" \
  --arg class "$CLASS" \
  --arg body "$TEXT" \
  --arg project "$PROJECT" \
  --arg note "$NOTE" \
  --arg link "$LINK" \
  --arg recommend "$RECOMMEND" \
  --arg channel "$FM_SLACK_CHANNEL" \
  --argjson options "$OPTIONS_JSON" \
  --argjson section_max "$SECTION_TEXT_MAX" \
  --argjson button_max "$BUTTON_TEXT_MAX" \
  --argjson button_cap "$BUTTON_MAX" \
  '
  def clip($n): if (length > $n) then .[0:($n - 1)] + "…" else . end;
  ($project | if . == "" then "" else " - " + . end) as $suffix
  | ($body | clip($section_max)) as $text
  | (if $mode == "decision" then "*Decision needed*" + $suffix
     else "*Update*" + $suffix end) as $heading
  | ($options
      | to_entries
      | map("• `" + .value.id + "` " + .value.label)
      | join("\n")) as $option_lines
  | [
      {type:"section", text:{type:"mrkdwn", text:($heading + "\n" + $text)}}
    ]
    + (if $mode == "decision" and $class == "hold" and $option_lines != ""
       then [{type:"section", text:{type:"mrkdwn", text:($option_lines | clip($section_max))}}]
       else [] end)
    + (if $link != ""
       then [{type:"section", text:{type:"mrkdwn", text:("<" + $link + ">")}}]
       else [] end)
    + (if $note != ""
       then [{type:"context", elements:[{type:"mrkdwn", text:($note | clip($section_max))}]}]
       else [] end)
    + (if $mode == "decision" and $class == "hold"
       then [{type:"context", elements:[{type:"mrkdwn",
         text:"Not answerable here - confirm this one in the trusted channel."}]}]
       else [] end)
    + (if $mode == "decision" and $class == "routine" and ($options | length) > 0
       then [{
         type:"actions",
         block_id:("fm_decision:" + $key),
         elements:($options[0:$button_cap] | map({
           type:"button",
           action_id:("fm_decision:" + $key + ":" + .id),
           value:($key + ":" + .id),
           text:{type:"plain_text", text:(.label | clip($button_max))}
         } + (if .id == $recommend then {style:"primary"} else {} end)))
       }]
       else [] end)
  | {
      text:(($heading | gsub("\\*";"")) + ": " + ($text | clip(200))),
      blocks:.
    }
  | (if $channel != "" then . + {channel:$channel} else . end)
  ' > "$SLACK_PAYLOAD"; then
  echo "fm-slack-post: cannot build Slack payload" >&2
  exit 3
fi

record_context() {
  local channel=$1 ts=$2 record now
  [ "$MODE" = decision ] || return 0
  now=${FM_SLACK_NOW_OVERRIDE:-$(date +%s)}
  case "$now" in
    ''|*[!0-9]*) now=0 ;;
  esac
  record=$(jq -cn \
    --arg key "$KEY" \
    --arg class "$CLASS" \
    --arg question "$TEXT" \
    --arg project "$PROJECT" \
    --arg channel "$channel" \
    --arg ts "$ts" \
    --argjson options "$OPTIONS_JSON" \
    --argjson recorded_at "$now" \
    '{key:$key, kind:"decision", class:$class, question:$question, project:$project,
      options:$options, channel:$channel, message_ts:$ts, recorded_at:$recorded_at}') || return 1
  fmslack_context_set "$STATE" "$KEY" "$record"
}

# --- dry run ----------------------------------------------------------------
if [ -n "$FM_SLACK_DRY" ]; then
  # Name the transport the live path would actually have selected, so a preview
  # is honest about whether this home could bind an answer to the message.
  if [ -n "$FM_SLACK_TOKEN" ] && [ -n "$FM_SLACK_CHANNEL" ]; then
    endpoint=chat.postMessage
  elif [ -n "$FM_SLACK_WEBHOOK" ]; then
    endpoint=webhook
  else
    endpoint=chat.postMessage
  fi
  if ! (set -o pipefail; jq -c --arg endpoint "$endpoint" '. + {endpoint:$endpoint}' "$SLACK_PAYLOAD" \
    | fmx_private_artifact_publish_stdin "$STATE/slack-outbox" "$KEY.json" 600); then
    echo "fm-slack-post: cannot write dry-run record" >&2
    exit 3
  fi
  record_context "" "" || {
    echo "fm-slack-post: cannot record decision context" >&2
    exit 3
  }
  echo "fm-slack-post: DRY RUN - recorded ${STATE}/slack-outbox/${KEY}.json, nothing posted" >&2
  printf '%s\n' "$KEY"
  exit 0
fi

# --- live post --------------------------------------------------------------
command -v curl >/dev/null 2>&1 || { echo "fm-slack-post: curl not found" >&2; exit 3; }
make_tmp_file SLACK_BODY || { echo "fm-slack-post: cannot create response file" >&2; exit 3; }

post_via_api() {
  local auth_file code rc ok err ts channel
  auth_file=$(fmslack_auth_header_file) || {
    echo "fm-slack-post: SLACK_BOT_TOKEN is unusable" >&2
    return 3
  }
  code=$(curl -m 10 -s -o "$SLACK_BODY" -w '%{http_code}' \
    -X POST \
    -H "@$auth_file" \
    -H 'Content-Type: application/json; charset=utf-8' \
    --data-binary "@$SLACK_PAYLOAD" \
    "$FM_SLACK_API/chat.postMessage" 2>/dev/null)
  rc=$?
  rm -f "$auth_file"
  [ "$rc" = 0 ] || { echo "fm-slack-post: Slack request failed" >&2; return 4; }
  case "$code" in
    2[0-9][0-9]) ;;
    *) echo "fm-slack-post: Slack returned HTTP $code" >&2; return 4 ;;
  esac
  ok=$(jq -r '.ok // false' "$SLACK_BODY" 2>/dev/null) || ok=false
  if [ "$ok" != true ]; then
    err=$(jq -r '.error // "unknown_error"' "$SLACK_BODY" 2>/dev/null) || err=unknown_error
    echo "fm-slack-post: Slack rejected the message: $err" >&2
    return 4
  fi
  ts=$(jq -r '.ts // ""' "$SLACK_BODY" 2>/dev/null) || ts=
  channel=$(jq -r '.channel // ""' "$SLACK_BODY" 2>/dev/null) || channel=
  [ -n "$channel" ] || channel=$FM_SLACK_CHANNEL
  record_context "$channel" "$ts" || {
    echo "fm-slack-post: posted, but could not record the decision context" >&2
    return 4
  }
  printf '%s\n' "$KEY"
  return 0
}

post_via_webhook() {
  local code rc
  # An incoming webhook has no channel argument and returns no timestamp, so a
  # decision posted this way is visible-only: nothing can bind an answer to it.
  make_tmp_file SLACK_HOOK_PAYLOAD || { echo "fm-slack-post: cannot create payload file" >&2; return 3; }
  jq -c 'del(.channel)' "$SLACK_PAYLOAD" > "$SLACK_HOOK_PAYLOAD" || {
    echo "fm-slack-post: cannot build webhook payload" >&2
    return 3
  }
  code=$(curl -m 10 -s -o "$SLACK_BODY" -w '%{http_code}' \
    -X POST \
    -H 'Content-Type: application/json' \
    --data-binary "@$SLACK_HOOK_PAYLOAD" \
    "$FM_SLACK_WEBHOOK" 2>/dev/null)
  rc=$?
  [ "$rc" = 0 ] || { echo "fm-slack-post: Slack webhook request failed" >&2; return 4; }
  case "$code" in
    2[0-9][0-9]) ;;
    *) echo "fm-slack-post: Slack webhook returned HTTP $code" >&2; return 4 ;;
  esac
  if [ "$MODE" = decision ]; then
    record_context "" "" || {
      echo "fm-slack-post: posted, but could not record the decision context" >&2
      return 4
    }
    if [ "$CLASS" = routine ] && [ "${#OPT_IDS[@]}" -gt 0 ]; then
      echo "fm-slack-post: posted through a webhook, so Slack returned no message timestamp; set SLACK_BOT_TOKEN and SLACK_DECISION_CHANNEL before relying on Slack answers" >&2
    fi
  fi
  printf '%s\n' "$KEY"
  return 0
}

if [ -n "$FM_SLACK_TOKEN" ] && [ -n "$FM_SLACK_CHANNEL" ]; then
  post_via_api
  exit $?
fi
if [ -n "$FM_SLACK_TOKEN" ] && [ -z "$FM_SLACK_CHANNEL" ] && [ -z "$FM_SLACK_WEBHOOK" ]; then
  echo "fm-slack-post: SLACK_BOT_TOKEN is set but SLACK_DECISION_CHANNEL is not; add the channel or a SLACK_WEBHOOK_URL" >&2
  exit 3
fi
post_via_webhook
exit $?
