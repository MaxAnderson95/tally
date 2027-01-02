# The Tally server

One `tally` binary is the server, the web app and the command line. Every machine that runs OpenCode runs its own server. Servers link to each other, and each one then answers for all of them.

## Install on Linux

Download `Tally-<tag>-linux-amd64.tar.gz` or `-linux-arm64.tar.gz` from a release, or build it with Go and Node 22.12 or newer:

```sh
npm --prefix web ci && npm --prefix web run build
bash scripts/build-server.sh linux/amd64 build/tally
```

Put the binary where it will stay, then install the systemd user service:

```sh
install -Dm755 tally ~/.local/bin/tally
tally service install
tally status
```

`service install` writes `~/.config/systemd/user/tally.service` and starts it. Run it again after replacing the binary or to change a setting. It saves the `TALLY_*` variables of the shell it runs in, except `TALLY_TOKEN` and `TALLY_URL`. A user service stops at logout unless `loginctl enable-linger` is on; the command says so when it is off. `tally service uninstall` removes the service and keeps its data.

## On a Mac

The Mac app contains the server and runs it as a launchd agent, `tech.maxanderson.tally.server`. The server starts when the app is first opened and at every login, and keeps running after the app quits. Opening an updated app restarts it on the new version. It logs to `server.log` in the state directory.

Tally appears under Login Items in System Settings, where it can be turned off. Before deleting the app, run `/Applications/Tally.app/Contents/MacOS/Tally --server off`, which stops the server and removes the agent but keeps its data. The command line is `/Applications/Tally.app/Contents/Helpers/tally`.

## Settings

| Variable | Default | Meaning |
| --- | --- | --- |
| `TALLY_LISTEN` | `127.0.0.1:7484` | Address and port to serve on |
| `TALLY_LOG_FILE` | standard error | A file to log to instead, in the state directory unless the path is absolute |
| `TALLY_NAME` | the hostname | This machine's name until a person chooses one in a client |
| `TALLY_OPENCODE_DB` | OpenCode's own location | OpenCode's credential database |
| `TALLY_OPENCODE_SERVICE` | `~/.local/state/opencode/service.json` | How to reach OpenCode when switching accounts |
| `TALLY_STATE_DIR` | `~/.local/state/tally` | Readings, links, client tokens and the reset journal |
| `TALLY_T3_DIR` | `~/.t3` | T3 Code home for cached Antigravity limits and thread ID lookup |
| `TALLY_TOKEN` | created in the state directory | The owner's API token, at least 16 characters |
| `TALLY_URL` | the local server | The server that commands talk to |

Keep the state directory. `resets.json` in it is what stops a repeated request from spending a second banked reset.

## Antigravity

In T3 Code, add one Antigravity provider instance per Google account. Sign in and enable **Show in Usage** on each instance you want to monitor. Check **Usage > Limits** in T3 Code first. Tally shows the same accounts under **Other accounts**, including separate Gemini and Claude/GPT limits when available.

Every two minutes, Tally runs `t3 usage limits` against the local T3 Code server. It looks for the server in `~/.t3/serve`, then `~/.t3`, and uses the matching installed runtime or `t3` on the server's `PATH`. Refresh in Tally rereads the cache. To ask for a new reading, refresh the provider in T3 Code. Tally never runs `agy`, reads Google credentials or calls Google.

Linked machines match accounts by email. Accounts without an email stay separate per machine and T3 instance. Tally marks readings stale ten minutes after T3 Code checked them, or immediately if the command fails. A failed read keeps the last limits until a successful read or a Tally restart. When a successful report no longer lists an account, that machine stops reporting it.

Antigravity accounts have no OpenCode login. You can pin them to the Mac menu bar, but switching, thread pins, failover, warm-ups and reset credits are unavailable. Activity still covers only OpenCode.

## Sign in from a browser or app

Every API request needs a token or a session, including requests from the same machine. Run `tally pair` on the server's machine, open the server's address and enter the code. A code works once, for ten minutes. `tally pair --read-only` creates one that can look but not change anything. The web app lists paired clients and can remove them.

## Link two machines

On the machine that can be reached, run `tally pair`. On the other, run:

```sh
tally link https://devbox.example.com ABCD-2345
```

Only that direction needs to work: the connection carries updates and commands both ways. Tally does not set up a tunnel or VPN. Use HTTPS, or HTTP inside a private network, because commands travel over the link. A linked server's token opens only that link, not the rest of the API.

`tally unlink devbox` on the machine that ran `tally link` removes it on both sides. If the other machine unlinks first, this one shows that its link was removed until you unlink here too.

A linked machine that is offline keeps showing its last report. Commands for it fail with a message and are never sent later.

## What a link shares

- **Subscriptions** appear once, matched by the provider's own account identifiers. If one account still appears twice, such as an OpenCode Go key and an OpenCode Console sign-in, mark the two as the same account.
- **Colors, pins and "same account" marks** are the same everywhere. The newest change wins.
- **The active account, failover rules and recorded activity** belong to each machine.
- **Credentials** never leave their machine.

## Sign-ins that end

Each machine judges its own logins, so an account can be signed out on one machine and keep working on another. A login counts as signed out when its provider refuses its token on that machine twice, at least a minute apart, or refuses to give OpenCode a new one, which the OpenCode plugin reports. A failed connection, a sleeping computer, a rate limit or a provider's own error never counts. Even while another machine reads the same account, Tally tries each machine's own token about every 10 minutes.

Every client then names the machine and what to do there. For Claude that is `/claude-login` in OpenCode. The message goes away by itself within seconds of a new sign-in. Until then Tally tries the refused token again every 15 minutes, in case the provider was wrong.

A new sign-in can give an account a new ID in OpenCode. The account then keeps its place in the failover list and in every pin, because Tally recognizes the provider account behind the new login. A replaced OpenCode Go or API key counts as a new account.

Anthropic ends a Claude sign-in about 30 days after it was made, however often it is used. When the login in OpenCode records that date, as `refreshExpires` in its metadata, Tally warns from 6 days before it. `/claude-login` renews it early. Anthropic can end the sign-in up to 3 days early. The Mac app can also notify you, once before a sign-in ends and once when it has.

## Failover

Failover is off until you turn it on for a provider on a machine and list the accounts it may use, in order. When any account-wide limit of the active account has 2% or less remaining, Tally switches to the first listed account with allowance left. The threshold can be changed. For an account that bills beyond its plan, because extra usage is on or it holds credits, a single model's limit counts too. An API key is used only if it is listed.

When you switch the default account yourself, failover sleeps for two hours for that provider on that machine. It leaves your choice in place even if the account runs out or signs out. Another manual change restarts the two hours, including Undo or signing in to a different default while the previous login is still saved. Tally keeps the wake time across restarts. If you switch in OpenCode while Tally is stopped, the two hours start when Tally detects the change. Pinned threads still use their own backups.

Accounts and Machines show when failover will wake. Choose **Wake now** or run `tally wake --machine Laptop anthropic` to apply the saved rules immediately. Omit `--machine` for the server's own machine.

Tally also goes back up the list. When it switched accounts itself and a subscription listed ahead of the active one has allowance again, it switches back to that one. Because keys bill per token, it leaves a key for any listed subscription. An account counts once it is 5 points above the threshold, so two slightly different readings don't cause a switch; a reset clears that easily. Once awake, failover leaves an account you chose only if it is used up or signed out on this machine. Before each switch Tally asks the provider whether it still accepts the next account's token, and skips an account that needs a sign-in. Failover does not move a thread pinned to an account.

Tally reads usage about every two minutes. With the OpenCode plugin installed it also sees usage in each response, so it can switch sooner.

## Pinned threads

[Tally's OpenCode plugin](../plugin/README.md) lets one thread use another account than the machine's active one. The server lists and changes these pins on any linked machine, through the plugin's tools or the API (`/api/v2/machines/{machineId}/thread-pins`). It accepts an OpenCode session ID, or the ID of a T3 Code thread, which it looks up in T3 Code's database under `~/.t3`.

A pin can name backup accounts. When the pinned account is used up, by the same measure as failover, the server moves the thread to the first backup with allowance left, API keys last, even if the thread is idle and failover is off. After a reset the thread returns to the best account of its pin, in the order you gave. Without a usable backup the thread stays, and the plugin moves it to the active account when the provider refuses it. The exception is an account that bills beyond its plan: its threads follow the active account at once if that has allowance, and go back to their pin after a reset. A pinned account that is signed out is left in the same way, for a backup or else for the active account, and the thread returns after a new sign-in. The server log names each thread it moves.

## API

`GET /api/v2/openapi.yaml` returns the contract, which is [api/openapi.yaml](../api/openapi.yaml) in this repository. `GET /api/v2/state` holds everything a client shows, and `GET /api/v2/events` streams it after every change. Machine-specific commands name their machine, and any server passes them on.

```sh
curl -H @<(printf 'Authorization: Bearer %s' "$(cat ~/.local/state/tally/token)") http://127.0.0.1:7484/api/v2/state
```

`/healthz` and `/readyz` need no token.

## Develop

`go run ./cmd/tally-demo` serves two linked machines with made-up accounts on ports 7494 and 7495. It contacts no provider and reads no real credentials.
