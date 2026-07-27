# Slack relay

The Slack relay lets a firstmate home mirror captain-facing decisions and milestone outcomes into a Slack channel.
It is a notification and decision surface, not a runtime backend: it never spawns or supervises work, so it sits beside the X-mode relay rather than beside `docs/tmux-backend.md` and the other spawn backends.
This document is the single owner of the relay's contract.
`bin/fm-slack-post.sh`'s header and `--help` own its exact flags and mechanics, and [configuration.md](configuration.md) owns the `.env` and environment schema.

The relay ships inert.
A home that puts no Slack credentials in its gitignored `.env` behaves exactly as it does today: every entrypoint is a silent no-op that writes nothing and calls nothing.

## Current scope

Outbound only.
Firstmate posts decisions and outcomes to Slack, and the captain still answers in the trusted channel.
A routine decision is posted with one button per option so the message is ready for an inbound path, but nothing yet receives a click.
Until inbound lands, treat Slack as a place to see what firstmate is waiting on, not a place to answer it.

## Opt in

Add credentials to the home's gitignored `.env`.
Tokens live only there; they are never committed and never echoed by any relay script.

```sh
SLACK_BOT_TOKEN=xoxb-...          # preferred; posts through chat.postMessage
SLACK_DECISION_CHANNEL=C0123ABC   # channel id the bot posts to; required with a bot token
SLACK_WEBHOOK_URL=https://hooks.slack.com/services/...   # simpler fallback transport
```

Either credential turns the relay on.
Environment values win over `.env`, so a direct invocation or a test can override without touching the home's credentials file.

## Slack app setup

For the webhook transport, create an incoming webhook for the target channel and copy its URL into `SLACK_WEBHOOK_URL`.
That is the fastest path and needs no app scopes, but Slack returns no message timestamp for a webhook post, so nothing can bind an answer to the message later.
A decision posted through a webhook prints that warning on stderr.

For the bot transport, create a Slack app in the workspace, add the `chat:write` bot scope, install the app, invite the bot to the target channel, and copy the bot token into `SLACK_BOT_TOKEN` with the channel id in `SLACK_DECISION_CHANNEL`.
The bot transport is the one to configure if you want Slack to become answerable, because `chat.postMessage` returns the channel and message timestamp that an inbound answer has to thread against.

## What firstmate posts

A decision posts as a Block Kit message: a heading naming the project, the question, an optional recommendation line, and the option set.
An outcome posts as a short message with an optional full link, which is how a PR URL or a review artifact reaches Slack.

```sh
bin/fm-slack-post.sh --decision deploy-auth --class routine \
  --project mfweb --recommend a --note 'Recommend a: smaller blast radius.' \
  --option a:'Ship the fix now' --option b:'Hold for review' \
  --text 'Deploy the auth fix tonight?'

bin/fm-slack-post.sh --outcome --project mfweb \
  --link 'https://github.com/owner/repo/pull/9' --text 'PR ready, checks green.'
```

Long or quote-heavy text should come from `--text-file <path>` or stdin (`--text-file -`) so it never has to survive a shell command line.

## Consent boundary

Slack credentials authorize visibility and, once inbound exists, reversible routine answers.
They never authorize a destructive, irreversible, or security-sensitive action, and they never authorize a PR merge.
That boundary is structural rather than remembered: `--class` is required on every decision and has no default.

- `--class routine` renders the options as clickable buttons and records a durable context entry that an answer can be routed back through.
- `--class hold` posts the same question for visibility with no buttons, no answerable element of any kind, and an explicit note that the decision must be confirmed in the trusted channel.

Use `hold` for PR merges and for anything destructive, irreversible, or security-sensitive.
An omitted or unrecognized class is a usage error, so a caller cannot fall into the answerable class by forgetting the flag.
When an inbound path delivers an answer, that answer is still validated through the `ask-user-authority` procedure before firstmate applies it; a Slack click delivers the captain's choice, it does not bypass authority.

## Durable state

A posted decision records `state/slack-context/<key>.json`:

```json
{"key":"deploy-auth","kind":"decision","class":"routine","question":"...","project":"mfweb",
 "options":[{"id":"a","label":"Ship the fix now"}],"channel":"C0DEC1",
 "message_ts":"1700000000.000100","recorded_at":1700000000}
```

That record is the durable link between a decision key and its Slack message, and it carries the class so an inbound answer can be refused for a `hold` decision.
Records are private (mode 600) volatile runtime state under `state/`.
They are pruned on a bounded window - `FM_SLACK_CONTEXT_MAX_AGE_SECS`, seven days by default - so an unanswered decision cannot accumulate forever.
Outcomes record nothing, because there is nothing to answer.

## Dry run

Set `FM_SLACK_DRY_RUN` truthy to compose without posting.
The would-be API body is recorded to `state/slack-outbox/<key>.json` with an `endpoint` marker naming the transport the live path would have selected, a `DRY RUN` summary goes to stderr, and the exit is 0.
Dry-run needs neither credentials nor `curl`, only `jq`, so a home can inspect exactly what Slack would receive before turning the relay on.

## Failure behavior

A post that does not land exits non-zero, and no decision is parked, so firstmate never believes a question reached the captain when it did not.
Exit 2 is a usage error, exit 3 is a missing dependency or incomplete configuration such as a bot token with no channel, and exit 4 means the post itself failed or Slack rejected it.
An unconfigured home exits 0 silently, which is what makes the relay safe to call unconditionally from the escalation path.

## Verification

Behavior is pinned by `tests/fm-slack-post.test.sh`, which stubs the network with a fake `curl` and covers the inert default, the routine and hold classes, both transports, failure handling, retention, and artifact privacy.
