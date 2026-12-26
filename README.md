# Tally for OpenCode

Tally's OpenCode plugin. It runs a thread on a different saved account, reports usage from provider responses to the Tally server, shows what is left in the prompt footer, and gives the agent Tally's tools.

It replaces the `session-account` plugin. Remove that one from your configuration, because the two answer the same calls. Existing pins carry over.

Requires OpenCode 2.6.7 or later.

## Install

Install the dependencies in a checkout of this repository:

```sh
cd plugin && bun install
```

Add the directory to `plugins` in `opencode.jsonc`, then restart OpenCode:

```jsonc
{ "plugins": ["/path/to/tally/plugin"] }
```

Run the Tally server on the same machine as the OpenCode server, reading the same OpenCode database. Pinning works without Tally; the rest is silent or says Tally is not running.

## Settings

The OpenCode server reads these from its environment:

| Variable | Default | Use |
| --- | --- | --- |
| `TALLY_URL` | `http://127.0.0.1:7484` | Address of the Tally server |
| `TALLY_TOKEN` | the token file | Token for the Tally server |
| `TALLY_STATE_DIR` | `$XDG_STATE_HOME/tally`, or `~/.local/state/tally` | Directory holding the server's `token` file |

## Terminal

The prompt footer shows the account this thread uses, with the account-wide window closest to its limit and its reset: `Work · 42% left, resets in 2h 10m`.

- `/account` pins this thread to an account. Choose **Follow default** to unpin it. From the home screen it starts a new thread, so the first message already uses the chosen account.
- `/machine-account` changes the default account on this or a linked machine. Pinned threads keep their account.

## Tools

- `tally_status`: every account with its remaining usage and resets, the active account on each machine, and this thread's pins.
- `tally_switch_account`: pins or unpins this thread, or changes a machine's default account.
- `tally_api`: any other call under `/api/v2`, such as failover rules or a refresh. It refuses to spend or acknowledge a banked reset unless the agent states that the user asked for that one. It always refuses pairing codes, links and clients, so no token reaches the model.

`userConfirmed` is the agent's own statement. The plugin cannot check that the user really asked.

## Pinned threads

A pin lasts until it is changed. Subagents use their parent thread's account, and a fork starts with a copy of the pin.

If the pinned account is removed, can't sign in, or runs out of usage, the thread returns to the default account, retries the request and adds a notice to the transcript. It does not go back by itself.

- Both accounts must sign in the same way: subscription to subscription, or API key to API key. Anthropic is the exception when `opencode-claude-auth` is installed, which sends each request in the format its account needs.
- While the default Anthropic account is a subscription, OpenCode shows no cost for any Claude thread, including one billed to an API key.
- Providers that sign requests instead of sending a token, such as Amazon Bedrock, can't be switched. The thread falls back to the default account with a notice.
- The model list and model settings still come from the default account.
- Only a thread's own model requests are switched. Image and video generation use the default account.
- Prompt caches belong to an account, so the first request after a switch re-reads the whole thread uncached.

## How it works

OpenCode picks a credential per provider and gives plugins no way to choose one per session. The plugin finds the default account's token and identifiers in each outgoing request and replaces them with the pinned account's (`swap.ts`), over HTTP and the WebSocket that OpenAI uses. `canReplace` in `rpc.ts` lists the providers that can mix subscriptions and API keys.

Pins are stored in the root session's metadata as `sessionAccount: { [integrationID]: credentialID }`. Other plugins read a session's account through the `session-account` RPC method `connection`; `overage-guard` and `opencode-claude-auth` do.

Usage comes from Anthropic's and ChatGPT's response headers, and from ChatGPT's `codex.rate_limits` WebSocket event (`usage.ts`). The plugin reports it for the login whose token the request carried, at most every 10 seconds per login, or at once when a window at 5% left or less changes. A model request never waits for it.

## Development

```sh
bun run types   # regenerate openapi.ts after api/openapi.yaml changes
bun run check
bun test
```

`go run ./cmd/tally-demo` in the repository root serves two linked machines with made-up accounts to try the plugin against. Point `TALLY_URL` and `TALLY_TOKEN` at what it prints.
