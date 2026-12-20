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
