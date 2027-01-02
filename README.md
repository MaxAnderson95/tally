<div align="center">

<img src="assets/brand/app.png" alt="Tally" width="112" height="112">

# Tally

**See what is left of every AI subscription, on every machine, and choose which account each machine uses.**

</div>

Tally reads the accounts you signed in to with [OpenCode](https://opencode.ai) and shows how much of each limit remains and when it resets. Run it on each machine that runs OpenCode and link them to see all your accounts in one place and switch any machine's account from any of them.

It covers Claude, ChatGPT, OpenCode Go, OpenCode Console and Grok subscriptions, and API keys for the same providers.

For Antigravity, turn on **Show in Usage** for each account in T3 Code's provider settings. Tally shows the [cached quotas](docs/SERVER.md#antigravity) under **Other accounts** and can pin them to the Mac menu bar. T3 Code owns sign-in and refreshes the limits.

<img src="assets/screenshots/web.png" alt="Tally in a browser, showing two machines and what is left for each account">

## Install

**Mac** (Apple Silicon, macOS 26 or newer): download `Tally-<version>-macos-arm64.dmg` from the [latest release](https://github.com/MaxAnderson95/tally/releases/latest), open it and drag Tally to Applications. The menu bar app contains the server and keeps it running, also after you quit the app and at login.

**Linux** (amd64 or arm64): download the `linux` archive from the same release, put `tally` in `~/.local/bin`, then run `tally service install`.

Then:

1. **Open it.** The Mac app needs no sign-in. For a browser or phone, run `tally pair` and enter the code at the server's address, `http://127.0.0.1:7484` by default.
2. **Link your other machines.** Run `tally pair` on one and `tally link <address> <code>` on the other.
3. **Add the [OpenCode plugin](plugin/README.md)** if you want one thread on a different account, or want your agent to check usage.

[docs/INSTALLATION.md](docs/INSTALLATION.md) covers the Mac app, updates and building from source. [docs/SERVER.md](docs/SERVER.md) covers the server, linking, access and settings.

## What it does

- **Limits:** each account's 5-hour, weekly and model limits, with the reset time. If you are using one too fast, Tally shows when it runs out.
- **Switching:** change a machine's account from any linked machine, your phone or the command line. OpenCode uses it from the next request. Threads pinned to an account keep it until that account is nearly used up.
- **Failover:** when the account in use has 2% left, switch to the best one with usage left on a list you choose, and go back up the list after a reset. It is off until you turn it on, and an API key is used only if you list it. Switching accounts yourself puts failover to sleep for two hours. Choose **Wake now** to resume sooner.
- **Warm-ups:** send one short prompt after a 5-hour window resets, so the next window starts early. Off by default. It uses a little allowance, and your provider may not permit it.
- **Banked resets:** see ChatGPT's reset credits and spend one after confirming it.
- **Activity:** tokens and requests recorded by OpenCode on each machine, with an estimate of what they would cost at API prices.
- **Menu bar:** pin accounts to keep their remaining percentages in view on the Mac.

OpenCode owns sign-in and account names. Tally opens its database read-only, never refreshes a token, and switches accounts through OpenCode's own local service. Credentials never leave their machine.

## On your phone

Tally does not open itself to the internet. Point a tunnel such as [OpenTunnel](https://opentunnel.xyz) or [Tailscale](https://tailscale.com) at a server's port, open the address in Safari, enter a code from `tally pair`, then choose Share > Add to Home Screen. Use a server on a machine that stays on: it shows the others' last readings while they are off.

## For agents and scripts

`tally status --json` prints everything Tally knows. The same data and every command are in the REST API under `/api/v2`, described by [api/openapi.yaml](api/openapi.yaml).

```sh
npx skills add MaxAnderson95/tally
```

adds a skill that teaches a coding agent to use both.

## More

- [Architecture decisions](docs/adr)
- [Provider research](docs/RESEARCH.md)
- [Visual design](docs/design.md)
