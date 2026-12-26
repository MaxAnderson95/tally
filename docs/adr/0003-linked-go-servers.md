# Linked Go servers replace the single Mac app

**Status:** accepted. Replaces ADRs 0001 and 0002.

Max runs OpenCode on several machines signed in to mostly the same subscriptions, and wants to see all of them once and choose the active account on each machine. Every machine that runs OpenCode therefore runs one Tally server: a Go process, separate from OpenCode, that reads the local credential database and answers a REST API. Servers link to each other over plain HTTP(S), and any server answers for all linked machines. The Mac app, web app, command line and OpenCode plugin are clients of one server.

A subscription's quota is shared by every machine signed in to it, so it appears once. The active account, failover rules and recorded activity belong to a machine and are never merged.

## Considered options

- **Clients connect to every server and merge** (T3 Code's model). Rejected: the merge would exist in Swift, TypeScript and the plugin, and a web page would need cross-origin access to every machine.
- **Run inside OpenCode as a plugin.** Rejected: one machine can run several OpenCode servers on one database, so the plugin would load more than once, and collection would stop whenever OpenCode restarts.
- **Keep the Swift app as the server.** Rejected: it depends on macOS APIs and cannot run on Linux.

## Consequences

- Servers agree on what a subscription is without talking to each other, because its ID is a hash of the provider's own account identifiers. OpenCode credential IDs and labels differ between machines and are never used for matching.
- Warm-ups and reset redemptions act on a subscription, so exactly one server may be responsible for each one.
- Tally does not depend on a tunnel or VPN. A link is a URL and a token.
- The API is `/api/v2` on port 7484. Tally 0.9 served `/api/v1` on 7483, so both can run on one Mac during the change.
- Every request needs a credential, including from the same machine. Each client gets its own token by pairing with a one-use code, so one can be revoked without touching the others.
