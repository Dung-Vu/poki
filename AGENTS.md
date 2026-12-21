# Poki personal fork — agent guide

This is a personal, trimmed fork of Poki (AGPL-3.0-only). It is not synced with upstream. Chat AI goes only through AGY Bridge (`bridge/agy/`, an OpenAI-compatible bridge to the `agy` CLI on the owner's Mac), saved in the app as a Custom Endpoint. Voice uses Fast Voice (on-device speech plus the chat model) and Gemini Live (Gemini API key). The app UI ships in English; Vietnamese is planned.

The iOS app targets iOS 18 and later and needs the iOS 27 SDK (Xcode 27) to build. The owner's Mac has no Xcode: the app is compiled only by `.github/workflows/fork-build-external-ipa.yml` on the `xcode-27` runner.

## Layout

| Area | Path | What lives here |
| --- | --- | --- |
| iOS app | `native/ios-app/` | SwiftUI app (`Poki/`), Live Activity widget (`PokiWidgets/`), shared code and String Catalogs (`Shared/`), packet-tunnel extension (`PokiTunnel/`), unit tests (`PokiTests/`). Xcode projects are generated from `project.yml` or `project-external.yml` (both include `project-base.yml`). |
| Swift packages | `native/ios/` | `PokiCore` (on-phone MCP server, approvals, runner supervision; spec in [docs/ios-core.md](docs/ios-core.md)), `PokiLoopback`, `RelayCheck`. |
| On-phone Rust launcher | `native/launcher/`, `native/patches/` | `libpoki_launcher.a` linked into the app. `native/launcher/fetch-idevice.sh` pins and patches `idevice`. |
| AGY Bridge | `bridge/agy/` | Zero-dependency Node 24 server: `/health`, `/v1/models`, `/v1/chat/completions` (SSE, vision, tools). `print-link.mjs` prints the `poki://agy-bridge` link. |
| Poki Setup (Mac) | `desktop/` | Rust workspace (`core`, `cli`, `bridge`) and the native macOS SwiftUI app (`desktop/mac/`). The Windows app was removed. |
| Poki CLI | `poki-cli/` | Mac pairing, shared files, local desktop automation (`native/ios-app/Poki/MacForward/` on the phone). |
| Loopback proxy modules | `deploy/proxy-modules/` | Modules that route `10.7.0.1` back to the iPhone. |

## Build and test

```sh
node --test bridge/agy/test/*.test.mjs
swift test --package-path native/ios/PokiCore
swift test --package-path native/ios/PokiLoopback
native/launcher/fetch-idevice.sh
cargo metadata --locked --format-version 1 --manifest-path native/launcher/Cargo.toml > /dev/null
cargo metadata --locked --format-version 1 --manifest-path desktop/Cargo.toml > /dev/null
POKI_SETUP_FILE_SECRETS=1 cargo test -p poki-setup-core -p poki-setup-cli --manifest-path desktop/Cargo.toml
swift test --package-path desktop/mac
```

Build the iPhone app on CI: `gh workflow run fork-build-external-ipa.yml --ref <branch>`. A Swift compile failure uploads `PokiExternal-build-log`. Generated Xcode projects, `Info.plist`, and `.entitlements` under `native/ios-app/` are gitignored; edit the `project*.yml` files instead.

## Rules

- Branch from `main` (`dev/`, `feat/`, `fix/`, `chore/` prefixes) and open a pull request into the fork's `main`. `.github/workflows/checks.yml` must pass.
- Commit messages, code comments, and English docs follow short imperative Conventional Commits. Keep secrets, tokens, pairing records, and private screen contents out of the repository.
- UI strings live in `native/ios-app/Shared/Localizable.xcstrings` (Live Activity: `Shared/LiveActivity.xcstrings`, permission prompts: `Poki/InfoPlist.xcstrings`). See [GLOSSARY.md](GLOSSARY.md) and [docs/ios-localization.md](docs/ios-localization.md).
- Bug fixes come with a test that fails on the old code. State the real test surface (CI build, unit tests, or a physical iPhone).
