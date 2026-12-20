# Installation and updates

Tally requires Apple Silicon and macOS 26 or newer. The app contains its native executable, reviewed pricing and logo resources, and matching compiled web assets. It needs neither Node nor a second Tally process at runtime. OpenCode owns authentication; it need not remain running for Tally to read its database.

## Build

On the build machine, use Swift 6.3 and Node 22.12 or newer:

```sh
bash scripts/build-app.sh
codesign --verify --deep --strict build/Tally.app
file build/Tally.app/Contents/MacOS/Tally
mkdir -p "$HOME/Applications"
ditto build/Tally.app "$HOME/Applications/Tally.app"
open "$HOME/Applications/Tally.app"
```

The script installs the web lockfile, typechecks/builds the SPA, builds arm64 release Swift, packages both resource bundles and Web, and signs the result with hardened runtime. It signs with the identity in `CODESIGN_IDENTITY`, or ad-hoc when that is unset, and sets `CFBundleShortVersionString` from `APP_VERSION` (default `0.0.0`). `CFBundleVersion` is the UTC packaging time as `YYYYMMDDHHMMSS`; Tally reports it as `appBuild` in the status API, so every rebuild changes the browser build identity. `Package.resolved`, `web/package-lock.json`, and `companion/package-lock.json` pin dependencies. No release is published by this script.

## GitHub releases

Pushing an annotated SemVer tag with a `v` prefix, such as `v1.2.3` (`git tag -a`), runs `.github/workflows/release.yaml`. Prerelease and build metadata suffixes are supported; prerelease tags such as `v1.2.3-rc.1` create GitHub prereleases. GitHub's tag filter matches candidate tags, and the workflow rejects invalid SemVer and lightweight tags before building.

The macOS 26 job uses Xcode 26.6 and Node 22. It checks the signing credentials before building, imports the Developer ID certificate into a temporary keychain, and runs the app build script with `APP_VERSION` set to the tag's version without any prerelease or build suffix (`v1.2.3-rc.1` gives `1.2.3`), which signs the app with the Developer ID Application identity. It then submits the app to Apple's notary service, staples the ticket, and checks that Gatekeeper accepts it as notarized Developer ID. `scripts/build-dmg.sh` packs the stapled app into a disk image, which the job signs with the same identity, notarizes, staples, and checks with Gatekeeper; it then mounts the image read-only, confirms it holds only `Tally.app` and the `Applications` link, verifies the mounted app's signature and notarization, and deletes the temporary keychain. A separate Ubuntu job downloads the image and creates a GitHub release with generated notes, a `Tally-<tag>-macos-arm64.dmg` asset such as `Tally-v1.2.3-macos-arm64.dmg`, and a `SHA256SUMS` file covering it. Only the release job has repository write permission. Release builds require Apple Silicon and macOS 26 or newer.

The macOS job also signs the stapled disk image with Sparkle's `sign_update` and verifies the signature. For a stable release, the Ubuntu job renders the generated notes to HTML, writes `appcast.xml` with `scripts/appcast.sh`, and attaches it to the release (`SHA256SUMS` does not list it), and it dispatches `.github/workflows/pages.yaml` on `main`, which publishes `site/` and that appcast to `https://tally.maxanderson.tech/updates/macos/appcast.xml`, the feed installed copies poll. Prereleases never reach the feed.

### Release signing

The release workflow fails in its first seconds unless the repository has these secrets and variables:

| Kind | Name | Contents |
| --- | --- | --- |
| secret | `DEVELOPER_ID_P12` | Base64 of a `.p12` holding the Developer ID Application identity |
| secret | `DEVELOPER_ID_P12_PASSWORD` | The `.p12` export password |
| secret | `APP_STORE_CONNECT_API_KEY` | The text of the App Store Connect API `.p8` key |
| variable | `APP_STORE_CONNECT_API_KEY_ID` | The key's Key ID |
| variable | `APP_STORE_CONNECT_API_ISSUER_ID` | The Issuer ID |
| secret | `SPARKLE_ED_PRIVATE_KEY` | The Sparkle EdDSA private key, as exported by `generate_keys -x` |

## First launch and settings

First launch saves loopback port 7483 and registers the main app with macOS ServiceManagement for launch at login. Settings shows the current login-item state and can disable it. If macOS requires approval, follow the displayed Login Items link. Registration failure remains visible and setup retries on next launch. Collection and HTTP run independently of the popover. Closing it leaves both running; Quit rejects commands, bounds redemption waiting to 15 seconds, and awaits HTTP shutdown. After a crash, reopen the app manually.

Settings accepts a database path, stable port from 1024 through 65535, optional exact HTTPS origin without a trailing slash/path, credentials, query or fragment, a web password, and an API token. Invalid listener settings are rejected before saving. Port collision never selects another port. Native collection continues with a web/API-unavailable message and Retry. Save settings restarts the listener; Retry after failure creates a new server lifetime. OpenCode Account names and authentication stay in OpenCode.

## Authentication

The web UI and API stay off until Settings has a web password, an API token, or both ([ADR 0002](adr/0002-app-level-http-auth.md)). Tally saves them in the login Keychain as `TALLY_SERVE_PASSWORD` and `TALLY_SERVE_TOKEN` under service `tech.maxanderson.tally`. Generate long random values, for example `openssl rand -base64 32`, and put the token in `~/.env_private` as `TALLY_SERVE_TOKEN=...` so the companion (through OpenCode's service environment) and shell clients send the same value. Loopback clients need the token too.

- **Browser:** sign in with the password, then open Settings > Sign-in and add a passkey. Later sign-ins use Face ID or Touch ID. A passkey works only at the address it was added from: `http://localhost:<port>` or the configured HTTPS origin. `127.0.0.1` supports the password only. Sessions last 30 days and survive app restarts.
- **Scripts and the companion:** send `Authorization: Bearer $TALLY_SERVE_TOKEN`.

Sessions are signed with a key in `~/Library/Application Support/Tally/serve-state.json`, which also holds the passkeys. Changing the password or token does not sign browsers out. To end every session, quit Tally, delete that file, then open Tally again; this also removes every passkey. A running Tally keeps the key and passkeys in memory and writes them back on the next passkey sign-in, so deleting the file while it runs revokes nothing. Release builds share one Developer ID signature, so updates read the Keychain items without asking. A locally built, ad-hoc signed app can ask once to read them; choose Always Allow.

## HTTPS access from other devices

Run a tunnel or proxy that forwards a public HTTPS hostname to `http://127.0.0.1:7483`, or the saved port, and preserves the external Host: OpenTunnel (`https://<route>.<id>.opentunnel.xyz`) or a personal Tailscale Serve proxy. Enter that exact HTTPS origin in Tally Settings and use it as the companion `baseURL`. For example, an origin `https://tally.example.opentunnel.xyz` permits Host `tally.example.opentunnel.xyz` and that browser mutation Origin. An explicit HTTPS port must also appear in Host and Origin. This example is not a provisioned endpoint.

Tally allows its loopback authorities and configured external authority only. Requests for the configured Host are treated as HTTPS, because the tunnel ends TLS and forwards plain HTTP. That Host sets the passkey origin and the `Secure` cookie flag. Mutations require `application/json`; browser Origin must match loopback or the configured origin. Bearer clients may omit Origin. No permissive CORS header is emitted.

On Max's Mac, the rootless Tailscale CLI uses `--socket="$HOME/.config/tailscale/tailscaled.sock"`. Inspect existing exposure with `tailscale --socket="$HOME/.config/tailscale/tailscaled.sock" serve status --json`. Adding a new service can reset approval for other services on this node, so configure and approve Tally as a separate operational task.

## Download approval and replacement

Release builds are signed with Developer ID and notarized, so Gatekeeper opens a downloaded release without an approval step. Open the disk image, drag `Tally.app` onto its `Applications` link (or copy it to `~/Applications`), then eject the image.

Builds before Developer ID signing used the bundle identifier `net.maxanderson.tally`; current builds use `tech.maxanderson.tally`. The first launch of a current build moves the old preferences domain and Keychain items to the new name and deletes the old copies. macOS asks once for each Keychain item, because the old ad-hoc build owns it; choose Always Allow. That launch also registers launch at login again under the new identifier, so a login item turned off before upgrading needs to be turned off again in Settings. System Settings > General > Login Items can still list the old registration; remove it there if it appears.

Sparkle installs updates from the release feed (see the README). For a manual update, Quit Tally and replace the complete `Tally.app` at the same installed path, then open it. Do not replace only the executable or Web directory. Keep `~/Library/Application Support/Tally` and app preferences: these retain identity/pins, readings, stable port and durable command history. Browsers reload when the returned app-build identity changes. Refresh or open the page again if the app is unavailable during replacement. The companion is separately packed and installed according to `companion/README.md`; API major 1 accepts additive fields and does not require matching release numbers.

## Tested environment

September 7, 2026: macOS 26.6.2, Apple Silicon, Swift 6.3.2, Node 22.22.2, installed OpenCode `v0.0.0-beta-19242`; companion development SDK `0.0.0-beta-19278`. Hummingbird is pinned to `80b4445a88503fc6c8062ec40631eb7f9d93b837`, React 19.2.4, TypeScript 5.9.3 and Vite 7.3.6. Source-revision evidence is recorded in `implementation/` and `docs/verification/`; inspected upstream source revisions are separate from the installed OpenCode binary version.
