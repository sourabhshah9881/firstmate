#!/usr/bin/env bash
# Behavior tests for the outbound Slack relay poster (fm-slack-post.sh).
#
# Two contracts dominate this suite. First, the relay must be INERT until a home
# puts Slack credentials in .env, so wiring it into firstmate's escalation path
# cannot change behavior for any existing home. Second, the consent boundary must
# be STRUCTURAL: a hold-class decision has to reach Slack with no answerable
# element at all, not merely with a warning next to its buttons.
#
# The network is stubbed with a fakebin `curl` so these stay hermetic: no ports,
# no Slack workspace, deterministic in CI. jq stays the real tool.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
# The client under test uses the real jq; make it resolvable regardless of where
# it is installed. Prepended after the fakebin so the fake curl still wins.
JQ_DIR=$(command -v jq 2>/dev/null) && JQ_DIR=$(dirname "$JQ_DIR") || JQ_DIR=
[ -n "$JQ_DIR" ] && BASE_PATH="$JQ_DIR:$BASE_PATH"
TMP_ROOT=$(fm_test_tmproot fm-slack-post-tests)

# A fakebin `curl` that mimics Slack: it reads its response from env
# (FAKE_SLACK_CODE / FAKE_SLACK_BODY), records each call to FAKE_CURL_LOG, writes
# the body to the script's -o file, and prints the HTTP code exactly as the real
# `-w '%{http_code}'` would.
make_fake_curl() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/curl" <<'SH'
#!/usr/bin/env bash
ofile="" method=GET data="" url="" auth=""
argv=$*
while [ $# -gt 0 ]; do
  case "$1" in
    -o) ofile=$2; shift 2 ;;
    -X) method=$2; shift 2 ;;
    --data-binary)
      case "$2" in
        @-) data=$(cat) ;;
        @*) data=$(cat -- "${2#@}") ;;
        *) data=$2 ;;
      esac
      shift 2
      ;;
    -H)
      case "$2" in
        @*) while IFS= read -r header; do case "$header" in Authorization:*) auth=$header ;; esac; done < "${2#@}" ;;
        Authorization:*) auth=$2 ;;
      esac
      shift 2
      ;;
    -m|-w) shift 2 ;;
    -s) shift ;;
    http://*|https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
if [ -n "${FAKE_CURL_LOG:-}" ]; then
  { echo "argv=$argv"; echo "method=$method"; echo "url=$url"; echo "auth=$auth"; echo "data=$data"; } >> "$FAKE_CURL_LOG"
fi
[ -n "$ofile" ] && printf '%s' "${FAKE_SLACK_BODY:-}" > "$ofile"
printf '%s' "${FAKE_SLACK_CODE:-200}"
SH
  chmod +x "$fakebin/curl"
  printf '%s\n' "$fakebin"
}

OK_BODY='{"ok":true,"channel":"C0DEC1","ts":"1700000000.000100"}'

# ---------------------------------------------------------------------------

test_inert_without_credentials() {
  local home fakebin log out rc
  home="$TMP_ROOT/inert"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")
  log="$home/curl.log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FAKE_CURL_LOG="$log" \
    "$ROOT/bin/fm-slack-post.sh" --decision d1 --class routine --option a:Ship --text 'Ship it?'); rc=$?
  expect_code 0 "$rc" "unconfigured exit"
  [ -z "$out" ] || fail "unconfigured post must be silent (got: $out)"
  [ ! -f "$log" ] || fail "unconfigured post must not call Slack"
  assert_absent "$home/state/slack-context" "unconfigured post must not record context"
  assert_absent "$home/state/slack-outbox" "unconfigured post must not record an outbox entry"
  pass "fm-slack-post is a hard no-op without Slack credentials (inert default)"
}

test_empty_env_token_overrides_env_file() {
  local home fakebin log out rc
  home="$TMP_ROOT/empty-env-token"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")
  log="$home/curl.log"
  printf 'SLACK_BOT_TOKEN=xoxb-dotenv\nSLACK_DECISION_CHANNEL=C1\n' > "$home/.env"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" SLACK_BOT_TOKEN='' SLACK_WEBHOOK_URL='' \
    FAKE_CURL_LOG="$log" \
    "$ROOT/bin/fm-slack-post.sh" --outcome --text 'done'); rc=$?
  expect_code 0 "$rc" "empty env token exit"
  [ -z "$out" ] || fail "empty env credentials must disable the relay despite .env (got: $out)"
  [ ! -f "$log" ] || fail "empty env credentials must not call Slack"
  pass "fm-slack-post treats explicitly empty env credentials as opted out"
}

test_dry_run_routine_renders_buttons_and_records_context() {
  local home fakebin log out rc outbox context
  home="$TMP_ROOT/dry-routine"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")
  log="$home/curl.log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 \
    FM_SLACK_NOW_OVERRIDE=1700000000 FAKE_CURL_LOG="$log" \
    "$ROOT/bin/fm-slack-post.sh" --decision deploy-auth --class routine \
      --project mfweb --recommend a --note 'Recommend a.' \
      --option a:'Ship the fix now' --option b:'Hold for review' \
      --text 'Deploy the auth fix tonight?' 2>/dev/null); rc=$?
  expect_code 0 "$rc" "dry-run routine exit"
  assert_contains "$out" "deploy-auth" "dry-run echoes the decision key"
  [ ! -f "$log" ] || fail "dry-run must not call Slack"
  outbox="$home/state/slack-outbox/deploy-auth.json"
  assert_present "$outbox" "dry-run records the would-be payload"
  expect_code 0 "$(jq -e '[.blocks[] | select(.type == "actions")] | length == 1' "$outbox" >/dev/null; echo $?)" \
    "routine decision renders exactly one actions block"
  assert_grep '"action_id":"fm_decision:deploy-auth:a"' <(jq -c '.' "$outbox") \
    "button action_id carries the decision key and option id"
  expect_code 0 "$(jq -e '[.blocks[] | select(.type == "actions") | .elements[] | select(.style == "primary")] | length == 1' "$outbox" >/dev/null; echo $?)" \
    "the recommended option is the only primary button"
  assert_grep '"endpoint":"chat.postMessage"' <(jq -c '.' "$outbox") \
    "dry-run names the transport the live path would have used"
  context="$home/state/slack-context/deploy-auth.json"
  assert_present "$context" "dry-run records the durable decision context"
  expect_code 0 "$(jq -e '.class == "routine" and (.options | length) == 2 and .recorded_at == 1700000000' "$context" >/dev/null; echo $?)" \
    "context records the class, options, and timestamp"
  pass "a routine decision renders answerable buttons and a durable context record"
}

test_hold_class_has_no_answerable_element() {
  local home out rc outbox
  home="$TMP_ROOT/dry-hold"; mkdir -p "$home"
  out=$(PATH="$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 \
    "$ROOT/bin/fm-slack-post.sh" --decision merge-pr-9 --class hold \
      --option a:Merge --option b:Wait \
      --text 'Merge https://example.test/pull/9?' 2>/dev/null); rc=$?
  expect_code 0 "$rc" "dry-run hold exit"
  outbox="$home/state/slack-outbox/merge-pr-9.json"
  assert_present "$outbox" "hold decision still posts for visibility"
  expect_code 0 "$(jq -e '[.blocks[] | select(.type == "actions")] | length == 0' "$outbox" >/dev/null; echo $?)" \
    "a hold decision must carry NO actions block"
  assert_no_grep '"type":"button"' "$outbox" "a hold decision must render no buttons"
  assert_grep 'confirm this one in the trusted channel' <(jq -r '.blocks[].elements[]?.text // empty' "$outbox") \
    "a hold decision names the trusted channel as the answer path"
  assert_grep 'Merge' <(jq -r '.blocks[].text.text // empty' "$outbox") \
    "a hold decision still lists its options as readable text"
  expect_code 0 "$(jq -e '.class == "hold"' "$home/state/slack-context/merge-pr-9.json" >/dev/null; echo $?)" \
    "context records the hold class so the inbound path can refuse an answer"
  pass "a hold-class decision reaches Slack with no answerable element (consent boundary)"
}

test_outcome_mode_records_no_context() {
  local home out rc outbox
  home="$TMP_ROOT/dry-outcome"; mkdir -p "$home"
  out=$(PATH="$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 \
    "$ROOT/bin/fm-slack-post.sh" --outcome --project mfweb \
      --link 'https://example.test/pull/9' --text 'PR ready, checks green.' 2>/dev/null); rc=$?
  expect_code 0 "$rc" "dry-run outcome exit"
  outbox="$home/state/slack-outbox/outcome.json"
  assert_present "$outbox" "outcome dry-run records the would-be payload"
  assert_grep 'https://example.test/pull/9' <(jq -r '.blocks[].text.text // empty' "$outbox") \
    "an outcome carries its full link"
  assert_absent "$home/state/slack-context" "an outcome must not park a decision context"
  pass "an outcome posts a link without parking a decision"
}

test_live_bot_token_post_records_channel_and_timestamp() {
  local home fakebin log out rc context
  home="$TMP_ROOT/live-api"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")
  log="$home/curl.log"
  printf 'SLACK_BOT_TOKEN=xoxb-secret-token\nSLACK_DECISION_CHANNEL=C0DEC1\n' > "$home/.env"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_SLACK_API_URL='https://slack.test/api' \
    FAKE_CURL_LOG="$log" FAKE_SLACK_CODE=200 FAKE_SLACK_BODY="$OK_BODY" \
    "$ROOT/bin/fm-slack-post.sh" --decision d-live --class routine --option a:Ship \
      --text 'Ship it?' 2>/dev/null); rc=$?
  expect_code 0 "$rc" "live bot-token exit"
  assert_contains "$out" "d-live" "a landed post echoes the decision key"
  assert_grep 'url=https://slack.test/api/chat.postMessage' "$log" "the bot-token path posts to chat.postMessage"
  assert_grep 'auth=Authorization: Bearer xoxb-secret-token' "$log" "the bot token is sent as a bearer header"
  grep '^argv=' "$log" | grep -F 'xoxb-secret-token' >/dev/null 2>&1 \
    && fail "the bot token must never appear in curl argv"
  assert_grep '"channel":"C0DEC1"' "$log" "the API payload names the configured channel"
  context="$home/state/slack-context/d-live.json"
  expect_code 0 "$(jq -e '.channel == "C0DEC1" and .message_ts == "1700000000.000100"' "$context" >/dev/null; echo $?)" \
    "context records the channel and message timestamp the inbound path needs"
  pass "a live bot-token post records the channel and message timestamp"
}

test_live_webhook_post_drops_channel_and_warns() {
  local home fakebin log err rc
  home="$TMP_ROOT/live-hook"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")
  log="$home/curl.log"
  printf 'SLACK_WEBHOOK_URL=https://hooks.slack.test/services/T/B/X\n' > "$home/.env"
  err=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" \
    FAKE_CURL_LOG="$log" FAKE_SLACK_CODE=200 FAKE_SLACK_BODY='ok' \
    "$ROOT/bin/fm-slack-post.sh" --decision d-hook --class routine --option a:Ship \
      --text 'Ship it?' 2>&1 >/dev/null); rc=$?
  expect_code 0 "$rc" "live webhook exit"
  assert_grep 'url=https://hooks.slack.test/services/T/B/X' "$log" "the webhook path posts to the webhook URL"
  grep '^data=' "$log" | grep -F '"channel"' >/dev/null 2>&1 \
    && fail "a webhook payload must not carry a channel field"
  assert_contains "$err" "no message timestamp" "a webhook decision warns that answers cannot bind"
  expect_code 0 "$(jq -e '.message_ts == ""' "$home/state/slack-context/d-hook.json" >/dev/null; echo $?)" \
    "a webhook decision records an empty timestamp rather than inventing one"
  pass "a webhook decision posts without a channel and warns that Slack answers cannot bind"
}

test_slack_api_rejection_fails_loudly() {
  local home fakebin err rc
  home="$TMP_ROOT/api-reject"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")
  printf 'SLACK_BOT_TOKEN=xoxb-t\nSLACK_DECISION_CHANNEL=C1\n' > "$home/.env"
  err=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" \
    FAKE_SLACK_CODE=200 FAKE_SLACK_BODY='{"ok":false,"error":"channel_not_found"}' \
    "$ROOT/bin/fm-slack-post.sh" --decision d-reject --class routine --option a:Ship \
      --text 'Ship it?' 2>&1 >/dev/null); rc=$?
  expect_code 4 "$rc" "Slack rejection exit"
  assert_contains "$err" "channel_not_found" "the Slack error is reported verbatim"
  assert_absent "$home/state/slack-context/d-reject.json" \
    "a rejected decision must not leave a context record claiming it was posted"
  pass "a Slack API rejection reports the error and parks no decision"
}

test_http_failure_fails_loudly() {
  local home fakebin err rc
  home="$TMP_ROOT/http-fail"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")
  printf 'SLACK_BOT_TOKEN=xoxb-t\nSLACK_DECISION_CHANNEL=C1\n' > "$home/.env"
  err=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" \
    FAKE_SLACK_CODE=500 FAKE_SLACK_BODY='' \
    "$ROOT/bin/fm-slack-post.sh" --outcome --text 'done' 2>&1 >/dev/null); rc=$?
  expect_code 4 "$rc" "HTTP failure exit"
  assert_contains "$err" "HTTP 500" "a non-2xx response is reported with its code"
  pass "a failed post exits non-zero so the caller knows it did not land"
}

test_bot_token_without_channel_is_a_configuration_error() {
  local home fakebin err rc
  home="$TMP_ROOT/no-channel"; mkdir -p "$home"
  fakebin=$(make_fake_curl "$home")
  printf 'SLACK_BOT_TOKEN=xoxb-t\n' > "$home/.env"
  err=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" \
    "$ROOT/bin/fm-slack-post.sh" --outcome --text 'done' 2>&1 >/dev/null); rc=$?
  expect_code 3 "$rc" "incomplete configuration exit"
  assert_contains "$err" "SLACK_DECISION_CHANNEL" "the missing configuration key is named"
  pass "a bot token with no channel and no webhook is an actionable configuration error"
}

test_usage_errors() {
  local home rc err
  home="$TMP_ROOT/usage"; mkdir -p "$home"
  run_post() {
    err=$(PATH="$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 \
      "$ROOT/bin/fm-slack-post.sh" "$@" 2>&1 >/dev/null); rc=$?
  }
  run_post --decision d --text hi
  expect_code 2 "$rc" "missing class exit"
  assert_contains "$err" "--class <routine|hold> is required" "an omitted class is refused, never defaulted"
  run_post --decision d --class maybe --text hi
  expect_code 2 "$rc" "unknown class exit"
  run_post --decision '../escape' --class routine --text hi
  expect_code 2 "$rc" "unsafe key exit"
  assert_contains "$err" "slug" "an unsafe decision key is refused"
  run_post --decision d --class routine --option noColon --text hi
  expect_code 2 "$rc" "malformed option exit"
  run_post --decision d --class routine --option a:A --recommend zz --text hi
  expect_code 2 "$rc" "unknown recommendation exit"
  run_post --outcome --class routine --text hi
  expect_code 2 "$rc" "class on an outcome exit"
  run_post --outcome
  expect_code 2 "$rc" "missing text exit"
  run_post --outcome --text ''
  expect_code 2 "$rc" "empty text exit"
  assert_absent "$home/state/slack-outbox" "a usage error must record nothing"
  pass "fm-slack-post refuses every malformed invocation before composing a message"
}

test_text_file_and_stdin_forms() {
  local home rc out body
  home="$TMP_ROOT/text-file"; mkdir -p "$home"
  body="$home/question.txt"
  printf "Question from a file, with \"quotes\" and \$dollars.\n" > "$body"
  out=$(PATH="$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 \
    "$ROOT/bin/fm-slack-post.sh" --decision d-file --class routine --option a:A \
      --text-file "$body" 2>/dev/null); rc=$?
  expect_code 0 "$rc" "--text-file exit"
  assert_grep "with \"quotes\" and \$dollars." <(jq -r '.blocks[0].text.text' "$home/state/slack-outbox/d-file.json") \
    "--text-file carries quote-heavy text through unmangled"
  out=$(printf 'From stdin.\n' | PATH="$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 \
    "$ROOT/bin/fm-slack-post.sh" --decision d-stdin --class routine --option a:A \
      --text-file - 2>/dev/null); rc=$?
  expect_code 0 "$rc" "stdin exit"
  assert_grep 'From stdin.' <(jq -r '.blocks[0].text.text' "$home/state/slack-outbox/d-stdin.json") \
    "the stdin form carries its text"
  pass "long or quote-heavy text reaches Slack through a file or stdin, never the command line"
}

test_long_text_and_labels_are_clipped_to_slack_limits() {
  local home rc long
  home="$TMP_ROOT/clip"; mkdir -p "$home"
  long=$(head -c 4000 < /dev/zero | tr '\0' 'x')
  PATH="$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 \
    "$ROOT/bin/fm-slack-post.sh" --decision d-long --class routine \
      --option a:"$long" --text "$long" >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "long text exit"
  expect_code 0 "$(jq -e '(.blocks[0].text.text | length) <= 2900' "$home/state/slack-outbox/d-long.json" >/dev/null; echo $?)" \
    "section text stays inside Slack's block limit"
  expect_code 0 "$(jq -e '[.blocks[] | select(.type == "actions") | .elements[].text.text | length] | max <= 75' "$home/state/slack-outbox/d-long.json" >/dev/null; echo $?)" \
    "button labels stay inside Slack's 75-character limit"
  pass "oversized text and labels are clipped instead of posted for Slack to reject"
}

test_button_count_is_capped() {
  local home rc i args
  home="$TMP_ROOT/many-options"; mkdir -p "$home"
  args=()
  for i in $(seq 1 14); do
    args+=(--option "opt$i:Option $i")
  done
  PATH="$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 \
    "$ROOT/bin/fm-slack-post.sh" --decision d-many --class routine "${args[@]}" \
      --text 'Pick one' >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "many options exit"
  expect_code 0 "$(jq -e '[.blocks[] | select(.type == "actions") | .elements[]] | length == 10' "$home/state/slack-outbox/d-many.json" >/dev/null; echo $?)" \
    "the actions block stops at the button cap"
  expect_code 0 "$(jq -e '(.options | length) == 14' "$home/state/slack-context/d-many.json" >/dev/null; echo $?)" \
    "the context still records every declared option"
  pass "too many options render a capped button row without dropping the recorded option set"
}

test_context_records_expire() {
  local home
  home="$TMP_ROOT/prune"; mkdir -p "$home"
  PATH="$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 FM_SLACK_NOW_OVERRIDE=1000000 \
    "$ROOT/bin/fm-slack-post.sh" --decision d-old --class routine --option a:A \
      --text 'stale question' >/dev/null 2>&1
  assert_present "$home/state/slack-context/d-old.json" "the first decision is parked"
  # A later post prunes anything past the retention window as a side effect.
  PATH="$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 FM_SLACK_NOW_OVERRIDE=2000000 \
    "$ROOT/bin/fm-slack-post.sh" --decision d-new --class routine --option a:A \
      --text 'fresh question' >/dev/null 2>&1
  assert_absent "$home/state/slack-context/d-old.json" "an unanswered decision past the window is pruned"
  assert_present "$home/state/slack-context/d-new.json" "the fresh decision survives the prune"
  pass "parked decisions expire on a bounded window instead of accumulating forever"
}

test_state_artifacts_are_private() {
  local home mode
  home="$TMP_ROOT/private"; mkdir -p "$home"
  PATH="$BASE_PATH" FM_HOME="$home" FM_SLACK_DRY_RUN=1 \
    "$ROOT/bin/fm-slack-post.sh" --decision d-priv --class routine --option a:A \
      --text 'Ship it?' >/dev/null 2>&1
  for target in state/slack-context/d-priv.json state/slack-outbox/d-priv.json; do
    if [ "$(uname)" = Darwin ]; then
      mode=$(stat -f %Lp "$home/$target")
    else
      mode=$(stat -c %a "$home/$target")
    fi
    [ "$mode" = 600 ] || fail "$target must be private (0600), got $mode"
  done
  pass "Slack state artifacts are written private"
}

test_inert_without_credentials
test_empty_env_token_overrides_env_file
test_dry_run_routine_renders_buttons_and_records_context
test_hold_class_has_no_answerable_element
test_outcome_mode_records_no_context
test_live_bot_token_post_records_channel_and_timestamp
test_live_webhook_post_drops_channel_and_warns
test_slack_api_rejection_fails_loudly
test_http_failure_fails_loudly
test_bot_token_without_channel_is_a_configuration_error
test_usage_errors
test_text_file_and_stdin_forms
test_long_text_and_labels_are_clipped_to_slack_limits
test_button_count_is_capped
test_context_records_expire
test_state_artifacts_are_private
