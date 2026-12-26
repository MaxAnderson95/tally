---
name: tally
description: Use when querying or checking API subscription usage, AI subscription quotas, remaining allowance, rate limits, reset times, or recorded token usage and costs. Also use for changing which account a machine uses, failover, installing Tally, checking whether it is running, or calling its REST API. Covers Anthropic/Claude, OpenAI/ChatGPT, OpenCode Go, OpenCode Console, and xAI/Grok subscriptions and API keys stored in OpenCode.
---

# Tally

Tally shows what is left of the AI subscriptions signed in to OpenCode and which account each machine uses. Every machine runs its own server, and linked servers answer for each other, so ask the local one.

If this OpenCode has Tally's plugin, use its tools instead of a shell: `tally_usage` for accounts and what is left, `tally_set_default_account` to switch a machine, `tally_list_pins`, `tally_pin_threads` and `tally_unpin_threads` for single threads, and `tally_api` for the rest.

## Rules

- **Never spend a banked reset** (`POST .../resets`) without the user's explicit permission for that one reset. Listing credits is safe.
- **Switch accounts, change failover, or link and unlink machines only when the user asks.** Switching to an API key bills per token, so say so first.
- **`null` means unknown or not applicable.** Never report it as zero used or unlimited.
- Keep tokens out of command arguments and output.

## Check usage

```sh
tally status          # a table of accounts, what is left, and where each is active
tally refresh         # read the providers now, then print the same
tally status --json   # everything, as the API's State
```

On a Mac the command is inside the app: `/Applications/Tally.app/Contents/Helpers/tally`.

In `State`, `subscriptions` holds each account once with its `usage.windows`; `machines[].logins` says which machine has it and which login is `active`. Join them on `subscriptionId`.

```sh
tally status --json | jq '
  .machines as $m | .subscriptions[] | . as $s
  | {name, provider, kind, stale: .reading.stale, observedAt: .reading.observedAt, error: .reading.error.message,
     activeOn: [$m[] | select(any(.logins[]; .active and .subscriptionId == $s.id)) | .name],
     windows: [.usage.windows[]? | {label, scope, remainingPercent, resetsAt, runsOutAt, resetPassed}]}'
```

- Report the window's label, percent remaining and reset time in the user's timezone. `runsOutAt` is when it runs out at the average pace so far, and is null when it will last.
- `scope: "model"` limits cover one model, not the account.
- When `stale` or `resetPassed` is true, say how old the reading is and why. Tally reads every two minutes by itself; refresh once if the user wants it now.
- A machine whose `connection` is `offline` shows its last report. Commands for it are refused, never queued.

## Change the active account

```sh
tally switch Work                                         # this server's machine
tally switch --machine laptop --provider openai Personal  # another one
```

This changes the default for that provider on that machine, from OpenCode's next request. Threads pinned to an account keep it.

## API

The server listens on `http://127.0.0.1:7484` unless `TALLY_LISTEN` says otherwise. Read the contract with `GET /api/v2/openapi.yaml` before calling anything that is not shown here.

```sh
tally_api() { curl --fail-with-body -sS --max-time 60 -H @<(printf 'Authorization: Bearer %s' "$(cat "${TALLY_STATE_DIR:-$HOME/.local/state/tally}/token")") "http://127.0.0.1:7484/api/v2$1" "${@:2}"; }
tally_api /state | jq '.machines[] | {id, name, connection}'
tally_api "/machines/$machine_id/activity" | jq '.days[-1]'
```

Activity is what OpenCode recorded on that machine for each of 30 local days: tokens and requests by provider and model, with an estimated cost at API prices. It is not a bill, and it does not say which account was used.

Errors are `{"error": {"code", "message"}}`. The message is written for the user.

## When it does not answer

1. `tally status` says when it cannot reach the server.
2. Linux: `systemctl --user status tally` and `journalctl --user -u tally`. Install or repair it with `tally service install`.
3. Mac: open Tally and look at Settings > General, which shows the server's state and what to do about it.
4. An account that needs sign-in is fixed in OpenCode, not in Tally.

Keep the state directory when troubleshooting. `resets.json` in it stops a repeated request from spending a second reset.

To install Tally, follow the [README](https://github.com/MaxAnderson95/tally#install).
