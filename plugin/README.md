# Tally for OpenCode

Tally's OpenCode plugin. It runs a thread on a different saved account, reports usage from provider responses to the Tally server, keeps every saved login's token fresh, shows accounts and what is left in the terminal, and gives the agent Tally's tools.

It replaces the `session-account`, `token-refresh` and `active-provider-account` plugins. Remove them from your configuration. Existing pins carry over.

Requires OpenCode 2.6.7 or later.

## Install

Add it to `plugins` in `opencode.jsonc`, in the same edit that removes the plugins it replaces:

```jsonc
{ "plugins": ["github:MaxAnderson95/tally#opencode-plugin"] }
```

OpenCode downloads it once and keeps that version. To get a newer one, run `opencode plugin update 'github:MaxAnderson95/tally#opencode-plugin'`.

A running OpenCode server applies the change within seconds, without a restart. Replies in progress continue. To go back, restore the old lines the same way; pins are kept.

Run the Tally server on the same machine as the OpenCode server, reading the same OpenCode database. Without Tally, `/account`, existing pins and token refresh still work; the rest is silent or says Tally is not running.

## Settings

The OpenCode server reads these from its environment:

| Variable | Default | Use |
| --- | --- | --- |
| `TALLY_URL` | `http://127.0.0.1:7484` | Address of the Tally server |
| `TALLY_TOKEN` | the token file | Token for the Tally server |
| `TALLY_STATE_DIR` | `$XDG_STATE_HOME/tally`, or `~/.local/state/tally` | Directory holding the server's `token` file |

## Terminal

The prompt footer shows the account this thread uses, with the account-wide window closest to its limit and its reset: `Work · 42% left, resets in 2h 10m`. The sidebar lists the account this thread uses for every provider with at least two. It also says which accounts on any machine need a new sign-in, or will within days. In a T3 Code delegate, both ignore a pin inherited from its parent thread.

When Tally or the plugin moves the open thread to another account, a short note says so: `Switched from Work 2 to Personal`. The agent isn't told. T3 Code has no place for such a note.

- `/account` pins this thread to an account. Choose **Follow default** to unpin it. From the home screen it starts a new thread, so the first message already uses the chosen account.
- `/machine-account` changes the default account on this or a linked machine. Pinned threads keep their account. A change puts that provider's [failover](../docs/SERVER.md#failover) to sleep on that machine for two hours.

## Tools

- `tally_usage`: every account with its remaining usage, resets and whether extra usage is on, the active account on each machine, and this thread's pins. Antigravity accounts show only the quotas cached by T3 Code. They have no OpenCode login to switch to or pin to a thread.
- `tally_set_default_account`: changes a machine's default account.
- `tally_list_pins`: every pinned thread on every machine, with its session and T3 Code thread IDs, account, tightest limit, whether extra usage is on, and backups. It flags accounts that were removed, need sign-in or have 10% or less left, and says when a machine can't be reached. Filters by account, provider or machine; archived threads on request.
- `tally_pin_threads`: pins one or more threads to an account, with optional backups. This thread by default.
- `tally_unpin_threads`: removes the pins of one or more threads, which return to the default account, or to their parent thread's pin.
- `tally_api`: any other call under `/api/v2`, such as failover rules or a refresh. It refuses to spend or acknowledge a banked reset unless the agent states that the user asked for that one. It always refuses pairing codes, links and clients, so no token reaches the model.

Pinning a pinned thread replaces its pin. The pin tools take T3 Code thread IDs or OpenCode session IDs and find the machine themselves. One thread that fails does not stop the rest.

`userConfirmed` is the agent's own statement. The plugin cannot check that the user really asked.

## Pinned threads

A pin lasts until it is changed. Subagents use their parent thread's account, and a fork starts with a copy of the pin.

A thread that T3 Code delegated uses its parent thread's pin and backups too, and follows later changes. When the account runs out during the delegate's work, the parent's pin moves. A pin on the delegate itself wins for that provider. Forks, threads launched on their own and work delegated to another machine do not inherit. `tally_list_pins` shows a delegate only when it has its own pin.

Two things move a pinned thread:

- **Before the account runs out, or when its sign-in ends:** the Tally server moves the thread to its first backup with usage left, and returns it to a better account of the pin after a reset or a new sign-in. The threshold is the one set for failover, 2% remaining unless changed. A thread on an account with extra usage on moves to the default account when no backup is ready. See [Pinned threads](../docs/SERVER.md#pinned-threads).
- **When a request fails** because the account was removed, can't sign in or is out of usage: the plugin moves the thread to a better account of its pin that has usage again, else to its next backup, else to the default account, and retries the request. A delegate whose own pin has no backup goes to its parent thread's pin instead. It skips backups that Tally shows as used up or that can't sign in, and takes an API key only after every subscription. A refused account keeps its place in the pin's order only if Tally shows it as used up or signed out; otherwise it leaves the pin. A thread that moves to the default account keeps its unused backups, and is then pinned to that account. If the default is an API key, the thread only follows it and keeps no backups.

Once a used-up account that the thread left has usage again, the Tally server moves the thread back to it.

- Both accounts must sign in the same way: subscription to subscription, or API key to API key. Anthropic is the exception when `opencode-claude-auth` is installed, which sends each request in the format its account needs.
- While the default Anthropic account is a subscription, OpenCode shows no cost for any Claude thread, including one billed to an API key.
- Providers that sign requests instead of sending a token, such as Amazon Bedrock, can't be switched. The thread falls back to the default account.
- The model list and model settings still come from the default account.
- Only a thread's own model requests are switched. Image and video generation use the default account.
- Prompt caches belong to an account, so the first request after a switch re-reads the whole thread uncached.

## When every account is out

These cover every account a thread may use: its pin and backups, the default account, and the failover list if failover is on. Accounts reachable only through sleeping failover count once it wakes. API keys and paid extra usage don't count as usage left.

- **Nearly out:** when each one is at the failover threshold or below, the agent is told once per outage to finish its step, save its work, say so in one sentence and keep working. The message says when usage is back and also appears in OpenCode's transcript. Subagents don't get it. A thread whose account has extra usage or credits doesn't either, because it can go on; `overage-guard` asks about that one.
- **Out:** a refused request waits instead of failing, so the thread and its subagents stay where they are. OpenCode and T3 Code show it as working. Within 15 seconds of the thread's account having usage again, through a reset, a switch or a new sign-in, the request goes out again after a pause of 5 to 15 seconds. At its next step the agent reads how long it waited.

A thread that had finished, was stopped or asks a question isn't waiting, so nothing starts it. If OpenCode restarts, it continues the interrupted thread itself, and the request waits again.

If Tally stops meanwhile, the request goes out again a minute after the reset it last knew of. If the provider refuses a request that was already sent again, the thread shows as retrying and tries every 11 minutes instead, and the tenth time after the reset. T3 Code ends a turn ten minutes after its first announced retry unless a single delay is longer, and OpenCode sends a request again at most ten times a step.

A refusal fails as before when Tally can't confirm that usage ran out, or when a reset wouldn't help, such as a subscription that ended.

## How it works

OpenCode picks a credential per provider and gives plugins no way to choose one per session. The plugin finds the default account's token and identifiers in each outgoing request and replaces them with the pinned account's (`swap.ts`), over HTTP and the WebSocket that OpenAI uses. For every thread, pinned or not, it also sets the ChatGPT account header to match the token, because OpenCode keeps the old header after another OpenCode process on the machine switches the default. `canReplace` in `rpc.ts` lists the providers that can mix subscriptions and API keys.

Pins are stored in the root session's metadata as `sessionAccount: { [integrationID]: credentialID }`, their backups as `tallyBackupAccounts: { [integrationID]: credentialID[] }`, and the used-up accounts they left as `tallyPreferredAccounts` in the same shape. A thread with only the last one follows the default account until the Tally server returns it to its pin. Other plugins read a session's account through the `session-account` RPC method `connection`; `overage-guard` and `opencode-claude-auth` do.

OpenCode sees a T3 Code delegate as an unrelated session, so for a thread without its own pin the plugin looks up the parent in T3 Code's database under `~/.t3` before each request (`t3.ts`), which takes a few milliseconds. If the lookup fails, the thread uses the default account.

Usage comes from Anthropic's and ChatGPT's response headers, and from ChatGPT's `codex.rate_limits` WebSocket event (`usage.ts`). The plugin reports it for the login whose token the request carried, at most every 10 seconds per login, or at once when a window at 5% left or less changes. A model request never waits for it.

## Token refresh

OpenCode refreshes a login's token only when a request uses it, so an unused account's token expires and Tally can no longer read its usage. Every two to three minutes the plugin asks OpenCode to resolve each saved login, and OpenCode refreshes the ones with under five minutes left. The plugin never handles the refresh itself. A login that fails is tried again after 15 minutes, then at doubling intervals up to 6 hours.

When a provider refuses to renew a login, the plugin tells the Tally server, which then shows that the login needs a new sign-in on this machine.

Each server process runs one loop, however many projects are open. Refreshes, failures and recoveries are logged to `~/.local/share/opencode/token-refresh.log`, or under `$XDG_DATA_HOME`.

## Development

```sh
bun install
bun run types   # regenerate openapi.ts after api/openapi.yaml changes
bun run check
bun test
```

`go run ./cmd/tally-demo` in the repository root serves two linked machines with made-up accounts to try the plugin against. Point `TALLY_URL` and `TALLY_TOKEN` at what it prints. To load a checkout, list the absolute path of this directory in `plugins` instead.

OpenCode cannot install a plugin from a subdirectory, so the `opencode-plugin` branch holds a copy of this directory at its root. Publish a change from an up-to-date `main`:

```sh
git push origin "$(git subtree split --prefix=plugin main):refs/heads/opencode-plugin"
```
