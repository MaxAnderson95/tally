# Installation and updates on a Mac

Tally needs an Apple Silicon Mac on macOS 26 or newer. For Linux, and for linking, access and server settings on either system, see [SERVER.md](SERVER.md).

## Install

1. Download `Tally-<version>-macos-arm64.dmg` from the [latest release](https://github.com/MaxAnderson95/tally/releases/latest). It is signed with Developer ID and notarized, so macOS opens it without a warning.
2. Open it, drag Tally to Applications and eject the image.
3. Open Tally. It starts the server inside the app, registers it to run in the background and turns on **Open Tally at login**.

The server keeps running after you quit the app, so linked machines and your phone still reach this Mac while it is awake. Settings > General turns the server off, shows what is wrong when it cannot run, and connects the app to another machine's server instead.

If Tally's menu bar item is hidden, by macOS or by a menu bar manager, open Tally again to get its window.

## Updates

Tally checks for a release once a day with [Sparkle](https://sparkle-project.org) and asks before installing it. While you work elsewhere, the popover's footer shows **Update to X.Y.Z**. Settings > General has **Check now** and the automatic switches. The new server starts when the updated app opens.

To update by hand, quit Tally, replace the whole `Tally.app` at the same path and open it.

## Coming from Tally 0.9 or older

This is a new program under the same name, and Sparkle offers it as an update. It starts with empty settings:

- **Pins, colors and warm-ups** have to be set again.
- **The web password, passkeys and API token** are gone. Each browser, phone or script pairs once with a code from Settings > Machines or `tally pair`.
- **The API** moved from `/api/v1` on port 7483 to `/api/v2` on port 7484. Point your tunnel at the new port.
- **The companion plugin** is replaced by [Tally's OpenCode plugin](../plugin/README.md). Remove the old one from `opencode.jsonc`, and `session-account`, `token-refresh` and `active-provider-account` too.

It does not read the old record of banked resets. If a reset was still waiting for an answer in the old app, check your limits before using another. The old data stays in `~/Library/Application Support/Tally`; delete it when you no longer want it.

## Remove

Stop the server first, because launchd otherwise keeps looking for it:

```sh
/Applications/Tally.app/Contents/MacOS/Tally --server off
```

Then quit Tally and delete the app. Its data stays in `~/.local/state/tally`.

## Build it yourself

You need Swift 6.3, Go and Node 22.12 or newer.

```sh
BUNDLE_ID=tech.maxanderson.tally APP_VERSION=1.0.0 bash scripts/build-app.sh
```

writes `build/Tally.app`, signed with `CODESIGN_IDENTITY` or ad-hoc when that is unset. Copy it to Applications with `ditto`. Without `BUNDLE_ID` the script builds a development app with its own service, port and data. After replacing an ad-hoc signed app, the server takes about 15 seconds to start.

## Releases

Pushing an annotated SemVer tag, such as `v1.0.0` (`git tag -a`), runs [release.yaml](../.github/workflows/release.yaml). It builds, signs and notarizes the Mac app and its disk image, builds the Linux servers, and publishes a GitHub release with `SHA256SUMS`. A stable release also updates the feed that installed copies check; a prerelease such as `v1.0.0-rc.1` does not.

The workflow stops at once unless the repository has these:

| Kind | Name | Contents |
| --- | --- | --- |
| secret | `DEVELOPER_ID_P12` | Base64 of a `.p12` holding the Developer ID Application identity |
| secret | `DEVELOPER_ID_P12_PASSWORD` | The `.p12` export password |
| secret | `APP_STORE_CONNECT_API_KEY` | The text of the App Store Connect API `.p8` key |
| variable | `APP_STORE_CONNECT_API_KEY_ID` | The key's Key ID |
| variable | `APP_STORE_CONNECT_API_ISSUER_ID` | The Issuer ID |
| secret | `SPARKLE_ED_PRIVATE_KEY` | The Sparkle EdDSA private key, as exported by `generate_keys -x` |
