## Reset credits

Never attempt to use Max's real reset credits without his explicit permission for that reset, including during testing. This includes clicking reset-use controls, submitting redemption requests, or calling provider consume endpoints. Test reset behavior only with synthetic fixtures and mocked provider responses unless Max explicitly authorizes a real reset.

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

A release ships one macOS asset, `Tally-<tag>-macos-arm64.dmg` (full tag, such as `Tally-v1.2.0-macos-arm64.dmg`), listed in `SHA256SUMS`; Sparkle downloads the same file. `scripts/build-dmg.sh <app> <out.dmg>` builds it from an already-built app, locally and in the release alike, and neither signs nor notarizes it. The image is a contract that drag-to-install helpers rely on: volume name `Tally`, and at its root only `Tally.app` and `Applications`, a symlink to `/Applications`. No background, `.DS_Store` layout, hidden files, license agreement, or encryption. The format is APFS with lzfse compression (`hdiutil create -fs APFS -format ULFO`), and the app is copied with `ditto` so framework symlinks and signatures survive.

The release runs in this order: build and sign the app, notarize and staple the app (so a copied app passes Gatekeeper offline), build the image, sign it with the Developer ID identity (`--timestamp`, no hardened runtime option), notarize and staple it, check it with `spctl -a -t open --context context:primary-signature`, mount it read-only to check the layout and the mounted app's signature and notarization, then sign it for Sparkle. Sparkle's signature must come last, because stapling changes the file.

## Sparkle updates

`Sources/TallyApp/Updater.swift` wraps Sparkle's `SPUStandardUpdaterController`. Tally has no Dock icon, so it opts into Sparkle's gentle reminders: Sparkle shows a scheduled update alert only when it can take focus, and otherwise the popover footer shows "Update to X.Y.Z". Settings > General > Updates has Check Now, the installed version, and the automatic check and install switches.

Changing these strands every installed copy on its current version, because each copy polls this feed and verifies updates against this key:

- `SUFeedURL` `https://tally.maxanderson.tech/updates/macos/appcast.xml` and `SUPublicEDKey` in `scripts/build-app.sh`. The private half is the `SPARKLE_ED_PRIVATE_KEY` repository secret, shared by all of Max's Mac apps.

`scripts/build-app.sh` embeds `Sparkle.framework` in `Contents/Frameworks` without its XPC services, which only sandboxed apps use, adds the `@executable_path/../Frameworks` rpath, and signs Sparkle's `Autoupdate` and `Updater.app`, then the framework, then the app. Do not sign with `--deep`. An ad-hoc build signs the app with `scripts/ad-hoc.entitlements` (`com.apple.security.cs.disable-library-validation`), because library validation under the hardened runtime refuses the ad-hoc Sparkle framework, which has no Team ID, and the app would die in dyld before `main`. A Developer ID build signs with no entitlements and keeps library validation.

For a stable release, `.github/workflows/release.yaml` also checks for `SPARKLE_ED_PRIVATE_KEY`, signs the stapled disk image with Sparkle's `sign_update` (from the Swift package's artifacts, so it matches the linked Sparkle), renders the generated notes to HTML through GitHub's markdown API, writes `appcast.xml` with `scripts/appcast.sh`, attaches it to the release, and runs `gh workflow run pages.yaml --ref main` (the publishing job has `actions: write` for this) to publish it. Sparkle compares `CFBundleVersion`, which is why it must keep increasing. Prereleases never reach the feed.

`site/` is the static site at `https://tally.maxanderson.tech`, deployed by `pages.yaml`. `/` is a placeholder kept free for a landing page; `/updates/macos/appcast.xml` is added at deploy time from the latest release. `pages.yaml` also runs on pushes to `site/` on `main`, republishing the latest release's appcast with the new site. GitHub Pages serves only deployments from `main`: a deployment from a tag reports success while the site keeps the last `main` deployment, so never call `pages.yaml` as a reusable workflow from the release. Its deploy job skips any ref other than `main`, and the repository's `github-pages` environment allows deployments from `main` only.
