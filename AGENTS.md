# Poki personal fork — agent guide

This is a personal, trimmed fork of Poki (AGPL-3.0-only). It is not synced with upstream. Chat AI goes only through AGY Bridge (`bridge/agy/`, an OpenAI-compatible bridge to the `agy` CLI on the owner's Mac), saved in the app as a Custom Endpoint. Voice uses Fast Voice (on-device speech plus the chat model, the default, no key) and Gemini Live (Gemini API key). The app UI ships in English and Vietnamese (Settings › Language).

The iOS app targets iOS 18 and later and needs the iOS 27 SDK (Xcode 27) to build. The owner's Mac has Xcode 27.3, so build it locally (below); `.github/workflows/fork-build-external-ipa.yml` on the `xcode-27` runner is a fallback whose hosted runner is often unavailable.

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
python3 native/ios-app/scripts/check-translations.py
swift test --package-path native/ios/PokiCore
swift test --package-path native/ios/PokiLoopback
native/launcher/fetch-idevice.sh
cargo metadata --locked --format-version 1 --manifest-path native/launcher/Cargo.toml > /dev/null
cargo metadata --locked --format-version 1 --manifest-path desktop/Cargo.toml > /dev/null
POKI_SETUP_FILE_SECRETS=1 cargo test -p poki-setup-core -p poki-setup-cli --manifest-path desktop/Cargo.toml
swift test --package-path desktop/mac
```

PokiTests run inside the app on a booted simulator: `native/ios-app/scripts/app-tests.sh <udid>` (build the Rust libraries for `aarch64-apple-ios-sim` first). Run it from a copy of the checkout outside `~/Documents`, or macOS blocks the simulator app from its own libraries and it hangs at launch. A notification or speech permission prompt left by an earlier test covers the app and fails the next screen tests, so restart the simulator before rerunning. Some tests already fail on the upstream base in this simulator, so compare with it before blaming a change.

Build the iPhone app locally with the same steps as `fork-build-external-ipa.yml`: `rustup target add aarch64-apple-ios`; `CARGO_NET_GIT_FETCH_WITH_CLI=true` for `cargo build --release --locked --target aarch64-apple-ios --manifest-path native/launcher/Cargo.toml` and `native/codex-voice/build.sh build aarch64-apple-ios` (git rewrites GitHub URLs to SSH); `native/ios-app/scripts/make-assets.sh`; `xcodegen generate --spec native/ios-app/project-external.yml`; `xcodebuild build` (Release, `generic/platform=iOS`, `CODE_SIGNING_ALLOWED=NO`); `native/ios-app/scripts/package-app.sh`. Xcode also needs `xcodebuild -downloadComponent MetalToolchain` once. CI fallback: `gh workflow run fork-build-external-ipa.yml --ref <branch>`. Generated Xcode projects, `Info.plist`, and `.entitlements` under `native/ios-app/` are gitignored; edit the `project*.yml` files instead.

## Rules

- Branch from `main` (`dev/`, `feat/`, `fix/`, `chore/` prefixes) and open a pull request into the fork's `main`. `.github/workflows/checks.yml` must pass.
- Commit messages, code comments, and English docs follow short imperative Conventional Commits. Keep secrets, tokens, pairing records, and private screen contents out of the repository.
- UI strings live in `native/ios-app/Shared/Localizable.xcstrings` (Live Activity: `Shared/LiveActivity.xcstrings`, permission prompts: `Poki/InfoPlist.xcstrings`). A new or changed English string needs its `vi` translation in the same change; `check-translations.py` fails without it. See [GLOSSARY.md](GLOSSARY.md) and [docs/ios-localization.md](docs/ios-localization.md).
- Bug fixes come with a test that fails on the old code. State the real test surface (CI build, unit tests, or a physical iPhone).
