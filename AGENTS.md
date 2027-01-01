## Reset credits

Never attempt to use Max's real reset credits without his explicit permission for that reset, including during testing. This includes clicking reset-use controls, submitting redemption requests, or calling provider consume endpoints. Test reset behavior only with synthetic fixtures and mocked provider responses unless Max explicitly authorizes a real reset.

## Product rules

- An API key is an account like any other, without quota windows. It bills per token, so a person confirms switching to one, and failover uses one only when it is on the list.
- Failover is off by default. It goes only to listed accounts, never moves a thread pinned to an account, and does nothing when every listed account is low. After its own switch it returns to a better listed subscription once that has allowance again. A manual change of default puts enabled failover to sleep for two hours on that machine and provider, until the deadline or Wake now. Once awake it leaves a person's choice only when used up or signed out.
- A used-up account's pinned threads move to their first backup with allowance, and return to a better account of the pin after its reset. Without a backup they stay, except that they leave an account that bills beyond its plan and follow the active one until the pin has allowance again.
- The agent never hears about an account switch. It hears once per outage, on the root session, when every account its thread may use is nearly out. A refused request then waits for usage in place: Tally never starts a thread.
- Each machine judges its own logins. Only a provider's refusal on that machine makes one signed out, never a failed connection, a rate limit or another machine's reading. Awake failover and pins leave a signed-out login and never pick one.
- Only a person can spend a banked reset, one confirmation per credit.
- The server opens OpenCode's database read-only, never refreshes a token, and changes accounts and thread pins through OpenCode's own service.
- Tally's OpenCode plugin (`plugin/`) applies thread pins to requests and keeps every saved login's token fresh by asking OpenCode to refresh it. It replaces the `session-account`, `token-refresh` and `active-provider-account` plugins, and answers the calls of the first.

## Code

`CONTEXT.md` defines the terms and `docs/adr/0003-linked-go-servers.md` explains the shape. `docs/design.md` is the visual spec for the web and Mac apps.

- `cmd/tally` is the server and command line. `internal/fleet` merges machines and carries out every command; `internal/collector` owns this machine's logins and readings; `internal/provider` and `internal/opencode` talk to the outside systems; `internal/httpapi` and `internal/access` serve the API and decide who may use it.
- A command for a machine runs on that machine's own route (`Fleet.Do`), whether it was asked here or over a link. Add new ones to `machineRoutes` in `internal/httpapi`.
- `go run ./cmd/tally-demo` serves two linked machines with made-up accounts. Use it for client work.
- Check Go changes with `go vet ./... && go test -race ./... && golangci-lint run`.
- `web/dist` is embedded in the binary. Run `npm --prefix web run build` before building a server that should have the web app.
- These are contracts: the files in the state directory, the link messages in `internal/fleet/link.go`, `api/openapi.yaml` with `api/types.go`, the `TALLY_*` environment variables, the commands and their `--json` output, and how `internal/provider` derives a subscription's identity. Changing that derivation stops servers on different versions from recognizing the same account.
- The Mac app is three Swift targets. `TallyClient` is the API client behind one observable class, `Tally`; `TallyService` keeps the server inside the bundle running through `SMAppService`; `TallyMac` is the app, whose `AppModel` connects them.
- In `TallyMac`, every color, size, font, duration and symbol is in `Theme.swift`, and screens are built from `Views/Parts.swift`. Ranking, naming and wording are plain functions in `Display/`, ported from the web files their comments name; change both together. `Session` runs one command at a time and shows its outcome; each window has a `Navigator`.
- To see a style change, run the test command above with `TALLY_SHOTS=$PWD/build/shots` and `--filter TallyMacTests`. It draws every screen and state offscreen, light and dark. Offscreen images miss what AppKit adds, such as the popover's frame, so also open the development app after changing `AppDelegate.swift`.
- `LiveTests` press the real controls against a fresh `tally-demo` whose address is in `TALLY_DEMO_URL`. Without it they are skipped, as in CI.
- `bash scripts/build-app.sh --build-system native` (with the `SDKROOT` above) builds a development app, `build/Tally Dev.app`, with its own identifier, port 7486 and data, and no access to OpenCode accounts. Run `"build/Tally Dev.app/Contents/MacOS/Tally" --server off` before deleting it, or launchd keeps its server. After a rebuild an ad-hoc signed server takes about 15 seconds to restart, because macOS first tries the old signature; a team signature restarts at once.
- To try the server without touching an installed one, set `TALLY_STATE_DIR` to a temporary directory and `TALLY_LISTEN` to a free port.

## Building and testing Swift locally

This Mac has Command Line Tools (Swift 6.4), not Xcode. Plain `swift build` and `swift test` fail here: the default MacOSX27 SDK breaks SwiftUI macros, and the default Swift Build system cannot compile the Swift Testing macros. Use the macOS 26 SDK and the native build system:

```sh
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk bash scripts/test-swift.sh --build-system native
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk swift build --build-system native
```

`scripts/test-swift.sh` adds the Command Line Tools Testing framework paths and forwards extra arguments to `swift test`. Invoke it with `bash`; the file is not executable. SwiftPM prints a deprecation warning for `--build-system native`, which is expected. CI runs on macOS 26 with Xcode (`DEVELOPER_DIR` in `.github/workflows/ci.yaml`), so a local pass with this toolchain is not a CI-equivalent check.

## Agent skills

### Issue tracker

Before working with issues, specs, or wayfinder maps, read `docs/agents/issue-tracker.md`. Issues live in MaxAnderson95/tally on GitHub.

### Triage labels

Before triaging, read `docs/agents/triage-labels.md` for the five default labels.

### Domain docs

Before exploring or designing, read `docs/agents/domain.md` for the single-context domain-doc rules.

## Release disk image

A release ships one macOS asset, `Tally-<tag>-macos-arm64.dmg` (full tag, such as `Tally-v1.2.0-macos-arm64.dmg`), beside the Linux server archives and listed in `SHA256SUMS`; Sparkle downloads the same file. `scripts/build-dmg.sh <app> <out.dmg>` builds it from an already-built app, locally and in the release alike, and neither signs nor notarizes it. The image is a contract that drag-to-install helpers rely on: volume name `Tally`, and at its root only `Tally.app` and `Applications`, a symlink to `/Applications`. No background, `.DS_Store` layout, hidden files, license agreement, or encryption. The format is APFS with lzfse compression (`hdiutil create -fs APFS -format ULFO`), and the app is copied with `ditto` so framework symlinks and signatures survive.

The release runs in this order: build and sign the app, notarize and staple the app (so a copied app passes Gatekeeper offline), build the image, sign it with the Developer ID identity (`--timestamp`, no hardened runtime option), notarize and staple it, check it with `spctl -a -t open --context context:primary-signature`, mount it read-only to check the layout and the mounted app's signature and notarization, then sign it for Sparkle. Sparkle's signature must come last, because stapling changes the file.

## Sparkle updates

`Sources/TallyMac/Updater.swift` wraps Sparkle's `SPUStandardUpdaterController`. Tally has no Dock icon, so it opts into Sparkle's gentle reminders: Sparkle shows a scheduled update alert only when it can take focus, and otherwise the popover footer shows "Update to X.Y.Z". Settings > General > Updates has Check Now, the installed version, and the automatic check and install switches.

Changing these strands every installed copy on its current version, because each copy polls this feed and verifies updates against this key:

- `SUFeedURL` `https://tally.maxanderson.tech/updates/macos/appcast.xml` and `SUPublicEDKey` in `scripts/build-app.sh`. The private half is the `SPARKLE_ED_PRIVATE_KEY` repository secret, shared by all of Max's Mac apps.

`scripts/build-app.sh` embeds `Sparkle.framework` in `Contents/Frameworks` without its XPC services, which only sandboxed apps use, adds the `@executable_path/../Frameworks` rpath, and signs the server and Sparkle's `Autoupdate` and `Updater.app`, then the framework, then the app. Do not sign with `--deep`. An ad-hoc build signs the app with `scripts/ad-hoc.entitlements` (`com.apple.security.cs.disable-library-validation`), because library validation under the hardened runtime refuses the ad-hoc Sparkle framework, which has no Team ID, and the app would die in dyld before `main`. A Developer ID build signs with no entitlements and keeps library validation.

For a stable release, `.github/workflows/release.yaml` also checks for `SPARKLE_ED_PRIVATE_KEY`, signs the stapled disk image with Sparkle's `sign_update` (from the Swift package's artifacts, so it matches the linked Sparkle), renders the generated notes to HTML through GitHub's markdown API, writes `appcast.xml` with `scripts/appcast.sh`, attaches it to the release, and runs `gh workflow run pages.yaml --ref main` (the publishing job has `actions: write` for this) to publish it. Sparkle compares `CFBundleVersion`, which is why it must keep increasing. Prereleases never reach the feed.

`site/` is the static site at `https://tally.maxanderson.tech`, deployed by `pages.yaml`. `/` is a placeholder kept free for a landing page; `/updates/macos/appcast.xml` is added at deploy time from the latest release. `pages.yaml` also runs on pushes to `site/` on `main`, republishing the latest release's appcast with the new site. GitHub Pages serves only deployments from `main`: a deployment from a tag reports success while the site keeps the last `main` deployment, so never call `pages.yaml` as a reusable workflow from the release. Its deploy job skips any ref other than `main`, and the repository's `github-pages` environment allows deployments from `main` only.
