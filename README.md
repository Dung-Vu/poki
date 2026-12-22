# Poki — bản fork cá nhân

Bản rút gọn của [Poki](https://github.com/JosssphZhou/poki) (AGPL-3.0-only) chỉ để dùng cá nhân: agent chạy ngay trên iPhone, đọc màn hình rồi tự chạm, gõ, cuộn trong app thật.

Khác với bản gốc:

- **AI cho chat:** chỉ qua **AGY Bridge** (`bridge/agy/`), bridge chạy trên Mac, gọi `agy` CLI và mở API kiểu OpenAI để Poki trên iPhone dùng như Custom Endpoint.
- **Voice:** Fast Voice (iOS nghe và đọc trên máy, "não" là model chat qua AGY) và Gemini Live (cần Gemini API key riêng).
- **Ngôn ngữ:** English (tiếng Việt thêm sau); đã bỏ tiếng Trung.
- **Phía máy tính:** chỉ giữ Poki Setup cho Mac (`desktop/`, không còn bản Windows) và Poki CLI (`poki-cli/`, ghép iPhone với Mac). Đã bỏ Poki MCP, Poki Agent, relay Cloudflare, quy trình release/promotion của upstream.

Fork này đã tách hẳn khỏi upstream, không còn kéo bản cập nhật về một cách tự động.

## Cấu trúc

| Phần | Đường dẫn |
| --- | --- |
| App iOS (SwiftUI, Live Activity, tunnel, test) | `native/ios-app/` |
| PokiCore, PokiLoopback | `native/ios/` |
| PokiLauncher (Rust, nhúng vào app) | `native/launcher/`, `native/patches/` |
| AGY Bridge | `bridge/agy/` |
| Poki Setup cho Mac | `desktop/` (`core`, `cli`, `bridge`, `mac`) |
| Poki CLI (ghép Mac, gửi file) | `poki-cli/` |
| Proxy module cho loopback `10.7.0.1` | `deploy/proxy-modules/` |

## Build và cài

1. Push nhánh lên fork, chạy **Actions → Fork Build External IPA** (`gh workflow run fork-build-external-ipa.yml --ref <nhánh>`).
2. Tải artifact `PokiExternal-unsigned`, kiểm tra `shasum -a 256 -c SHA256SUMS`, cài bằng Sideloadly hoặc Poki Setup.
3. Trên Mac chạy AGY Bridge (`node bridge/agy/server.mjs`, xem `bridge/agy/README.md`), rồi `node bridge/agy/print-link.mjs` để lấy link/QR `poki://agy-bridge` và quét trên iPhone.

Chi tiết: [docs/fork-gemini-sideload.md](docs/fork-gemini-sideload.md).

## Kiểm tra

```sh
node --test bridge/agy/test/*.test.mjs
swift test --package-path native/ios/PokiCore
cargo metadata --locked --format-version 1 --manifest-path desktop/Cargo.toml > /dev/null
```

Giấy phép: AGPL-3.0-only, giữ nguyên `LICENSE`, `THIRD_PARTY_NOTICES.md` và `third_party/`.
