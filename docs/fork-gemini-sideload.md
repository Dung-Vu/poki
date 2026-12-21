# Tự build `PokiExternal.ipa` trên GitHub Actions, cài lên iPhone & cấu hình Gemini

Hướng dẫn này dành cho người dùng chỉnh sửa Poki cục bộ trên máy Mac **không cài Xcode**, build file `PokiExternal.ipa` không ký qua GitHub Actions trên fork cá nhân, cài lên iPhone bằng **Sideloadly** hoặc **Poki Setup**, và dùng **Google Gemini** làm mô hình chính.

---

## 1. Build `PokiExternal.ipa` trên fork cá nhân (không cần Xcode)

Workflow [`.github/workflows/fork-build-external-ipa.yml`](../.github/workflows/fork-build-external-ipa.yml) được thiết kế riêng cho fork cá nhân:

- Chỉ chạy thủ công (`workflow_dispatch`), không cần secrets R2, chứng chỉ ký Apple hay cấu hình release của upstream.
- Không bị khóa cứng theo bản Xcode cố định trong `config/release-toolchain.json` của upstream (`.github/actions/build-ipa/action.yml`), đồng thời tự kiểm tra và tải `MetalToolchain` nếu runner thiếu.
- Tự động cache `PokiLauncher`, `Codex Voice` và `DerivedData`/`SwiftPM` để các lần build lại sau khi sửa code Swift nhanh hơn đáng kể.

### Yêu cầu runner & SDK

- **Runner**: Workflow dùng `runs-on: xcode-27` — đây là runner chuẩn Apple Silicon do GitHub cung cấp (**miễn phí** trên fork công khai; tính phút macOS chuẩn trên repo riêng tư).
- **Lý do cần `xcode-27` (Xcode 27 / iOS 27.0+ SDK)**: Mặc dù deployment target của Poki là **iOS 18.0** (`native/ios-app/project-base.yml`, nên IPA vẫn cài được trên iOS 18+), mã nguồn Swift ở nhánh hiện tại dùng trực tiếp các API biên dịch của iOS 27.0 SDK (`IntentExecutionTargets` trong `Shared/PokiEntry.swift` và `WKNavigationAction.mainFrameNavigation` trong `Poki/Browser/PokiBrowser.swift`) cùng iOS 26.0 SDK (`Glass.swift`, `AppAudioContext.swift`). Do đó `macos-15` (Xcode 16) và `macos-26` (Xcode 26) không thể biên dịch bản hiện tại.

### Các bước chạy workflow

1. **Fork repository** này về tài khoản GitHub cá nhân, sau đó vào tab **Actions** trên fork và bật GitHub Actions.
2. Chỉnh sửa mã nguồn trên Mac (không cần Xcode) và push lên branch trong fork của bạn.
3. Trên GitHub, mở **Actions → Fork Build External IPA → Run workflow**, chọn branch cần build:
   - `version` *(tùy chọn)*: ghi đè `CFBundleShortVersionString` (mặc định đọc từ `native/ios-app/VERSION`).
   - `build` *(tùy chọn)*: ghi đè số `CFBundleVersion` (mặc định là `github.run_number`).
   - `enable_siri_tools` *(mặc định `false`)*: chỉ bật khi muốn biên dịch kèm Siri AI tool intents (`@AppIntent(.tool)`, cần iOS 27.3+ SDK).

   Hoặc kích hoạt nhanh từ Terminal bằng GitHub CLI:
   ```sh
   gh workflow run fork-build-external-ipa.yml --ref <ten-branch>
   ```
4. Khi job hoàn tất, tải artifact **`PokiExternal-unsigned`**, gồm 3 file:
   - `PokiExternal.ipa` — bản External không ký (gồm `Poki.app` + `PokiWidgets.appex`, **không** có `PokiTunnel.appex`).
   - `Poki-signing.zip` — file entitlements cụ thể cho bản External (dùng khi cài bằng Poki Setup).
   - `SHA256SUMS` — mã băm kiểm tra toàn vẹn (`shasum -a 256 -c SHA256SUMS`).

*(Nếu build lỗi biên dịch Swift, tải artifact `PokiExternal-build-log` chứa `build/app-external.log` để xem chi tiết lỗi mà không cần cài Xcode cục bộ.)*

---

## 2. Cài đặt lên iPhone: Sideloadly vs Poki Setup

### Đặc điểm của bản External (`project-external.yml`)

- **Không cần tài khoản Apple Developer trả phí**: Bản External bỏ extension `PokiTunnel` và quyền Network Extension (`packet-tunnel-provider`), nên có thể ký bằng **Apple ID miễn phí** (hạn 7 ngày, tối đa 3 app cài cùng lúc, 10 App ID/tuần).
- **App Group & Live Activity Widget (`PokiWidgets.appex`)**:
  - Cả app chính (`Poki.app`) và widget (`PlugIns/PokiWidgets.appex`) cần được cấp **cùng một App Group** (mặc định `group.nz.zheha.poki`, hoặc tên đã được công cụ ký thêm hậu tố Team ID) để hiển thị ảnh xem trước Live Activity và nút **Approve / Deny**. Xem thêm [`docs/resigned-storage.md`](resigned-storage.md).
  - Khi cài và gia hạn, luôn **giữ lại widget extension** và dùng **cùng một Apple ID + cùng một công cụ ký**. Không xóa app khi gặp lỗi gia hạn vì xóa app sẽ mất dữ liệu hội thoại.

| Tiêu chí | Poki Setup *(khuyên dùng)* | Sideloadly |
| --- | --- | --- |
| Tự động đồng bộ App Group cho App + Widget | Có (đọc trực tiếp từ `Poki-signing.zip`) | Cần giữ nguyên Extension khi ký |
| Tự chép pairing file & mount DDI | Tự động khi cài | Cần chạy thêm `poki-setup prepare-device` qua USB |
| Tự gia hạn mỗi 7 ngày (Apple ID miễn phí) | Tự kiểm tra mỗi 6 giờ khi còn ≤ 2 ngày (nếu giữ app mở trên Mac/PC) | Gia hạn qua Wi-Fi/USB của Sideloadly |
| Phù hợp khi | Muốn một công cụ lo trọn bộ cài + DDI + gia hạn | Đã quen dùng Sideloadly và muốn tự quản lý ký |

### Cách A: Cài bằng Poki Setup (Mac)

1. Tải **Poki Setup** (`.dmg` cho macOS) từ bản phát hành mới nhất của upstream (xem [`desktop/README.md`](../desktop/README.md)).
2. Giải nén artifact `PokiExternal-unsigned` sao cho **`PokiExternal.ipa` và `Poki-signing.zip` nằm trong cùng một thư mục**.
3. Cắm iPhone qua cáp USB, mở khóa và nhấn **Trust**, đăng nhập **Apple Account** trước (qua giao diện Poki Setup hoặc CLI `login`), sau đó chọn một trong hai cách:
   - **Qua giao diện Poki Setup**: Đăng nhập GitHub tại **Developer → GitHub Account** để mở khóa mục **Test Builds**, rồi vào **Developer → Test Builds → Install IPA File** → chọn `PokiExternal.ipa` (Poki Setup tự nhận `Poki-signing.zip` nằm cạnh).
   - **Qua CLI tích hợp trên macOS *(không cần đăng nhập GitHub)***:
     ```sh
     POKI_SETUP="/Applications/Poki Setup.app/Contents/MacOS/poki-setup"
     # Bắt buộc đăng nhập Apple Account trước (nếu chưa đăng nhập trên Poki Setup GUI):
     "$POKI_SETUP" login <apple-id@example.com> --keep-password
     "$POKI_SETUP" install \
       --ipa /duong-dan/toi/PokiExternal.ipa \
       --signing-zip /duong-dan/toi/Poki-signing.zip
     ```
4. Trên iPhone, tin cậy nhà phát triển tại **Settings → General → VPN & Device Management**, bật **Developer Mode** (máy khởi động lại 1 lần), rồi mở Poki.

### Cách B: Cài bằng Sideloadly + mount DDI bằng `poki-setup prepare-device`

1. Mở **Sideloadly**, kéo thả `PokiExternal.ipa`, nhập Apple ID, kết nối iPhone qua USB và nhấn **Start**.
   - **Lưu ý**: Giữ nguyên extension (`PokiWidgets.appex`) và để Sideloadly giữ/ghi lại cùng một App Group cho cả app lẫn widget nếu bạn dùng Live Activity và phê duyệt nhanh.
2. Trên iPhone:
   - Tin cậy chứng chỉ tại **Settings → General → VPN & Device Management**.
   - Bật **Settings → Privacy & Security → Developer Mode** (xác nhận sau khi khởi động lại).
   - Nếu đang ở **iOS 18–26**, bật thêm **Settings → Developer → Enable UI Automation**.
3. **Mount Developer Disk Image (DDI) qua USB mà không động vào chữ ký Sideloadly**:
   - **Không** chạy `poki-setup install` trên bản đã cài bằng Sideloadly (tránh ghi đè chứng chỉ/danh tính ký).
   - Dùng lệnh `discover` để lấy đúng `udid` và `bundle-id` đã cài trên iPhone, rồi chạy `prepare-device` ([`desktop/README.md`](../desktop/README.md#prepare-an-existing-installation-over-usb)):
     ```sh
     POKI_SETUP="/Applications/Poki Setup.app/Contents/MacOS/poki-setup"
     "$POKI_SETUP" discover --json
     "$POKI_SETUP" prepare-device --udid <PHONE_UDID> --bundle-id <EXACT_INSTALLED_BUNDLE_ID> --json
     ```
   - *(Nếu chỉ cắm một iPhone, có thể bỏ `--udid`. Nếu Sideloadly đổi tên/Bundle ID của app, lấy đúng ID từ Sideloadly hoặc `discover --bundle-id <ID>`.)*
4. Khi đến hạn 7 ngày hoặc có bản build mới, tiếp tục gia hạn/cài đè bằng **chính Sideloadly và cùng Apple ID**.

### Local Connection (`10.7.0.1`) & LocalDevVPN

Vì bản External không nhúng `PokiTunnel`, Poki cần một ứng dụng VPN phản xạ kết nối loopback về `10.7.0.1`:

- **App miễn phí**: Cài **LocalDevVPN** từ App Store, mở ứng dụng và nhấn **Connect**, sau đó kiểm tra trong Poki tại **Settings → Setup → Local Connection**.
- **Hoặc app proxy có sẵn**: Poki cũng hỗ trợ Karing, Surge, Loon, Shadowrocket (*Settings → Other → Include Route 10.7.0.1/32*), sing-box… (xem hướng dẫn từng app ngay trong **Settings → Setup → Local Connection**).
- **Chỉ cần bật LocalDevVPN khi thiết lập lần đầu và sau mỗi lần khởi động lại (reboot) iPhone**:
  - Sau khi iPhone khởi động lại, iOS sẽ gỡ Developer Disk Image (DDI), nên bạn cần Wi-Fi + bật LocalDevVPN (hoặc chạy lại `poki-setup prepare-device` qua USB) để mount lại DDI lần đầu cho phiên boot mới.
  - Khi DDI đã được mount thành công trong phiên boot hiện tại, tự động hóa in-process của Poki chạy cục bộ (`local_ddi`, xem [`docs/ios-loopback.md`](ios-loopback.md)) mà **không cần giữ LocalDevVPN bật liên tục** (kể cả trên 4G/5G). Bạn chỉ cần bật lại LocalDevVPN khi **reboot máy**, kiểm tra pairing hoặc khi muốn tự gia hạn trên điện thoại.

---

## 3. Cấu hình AI: AGY Bridge cho chat, Gemini cho voice

Bản fork cá nhân chỉ còn 2 provider: **Custom Endpoint** (dùng cho AGY Bridge) và **Gemini** (dùng cho Gemini Live). Các provider Anthropic, OpenAI, ChatGPT, DeepSeek, OpenRouter đã bị ẩn khỏi app.

### 3.1. Chat qua AGY Bridge (mặc định)

1. Trên Mac, chạy AGY Bridge (đã cài sẵn dạng LaunchAgent `com.bonario.poki-agy-bridge`, hoặc chạy tay `node bridge/agy/server.mjs`, xem [`bridge/agy/README.md`](../bridge/agy/README.md)).
2. Lấy link 1 chạm: `node bridge/agy/print-link.mjs`, mở link `poki://agy-bridge?...` trên iPhone (hoặc quét QR) rồi nhấn **Allow**.
3. Hoặc trong app: **Settings → Models → Add Provider → Custom Endpoint → Scan AGY Bridge QR**.
4. Poki lưu địa chỉ `.local` của Mac và các địa chỉ dự phòng (Tailscale/LAN), key lưu trong Keychain, model mặc định `gemini-4-hydrogen-low`.

### 3.2. Gemini Live (voice realtime, cần Gemini API key)

`agy` chỉ trao đổi **chữ** nên AGY Bridge không chuyển được voice realtime. Muốn hội thoại giọng nói tự nhiên thì cần key Gemini riêng:

1. Tạo API key (`AIza…`) tại [Google AI Studio](https://aistudio.google.com).
2. **Settings → Models → Add Provider → Gemini**, dán key, **Test Connection**, **Save**.
3. **Settings → Voice Interaction → Standard Voice**, chọn model Live (ví dụ `gemini-4-live`) và giọng đọc.
4. Khi đã có AGY Bridge, lưu key Gemini chỉ bật Gemini Live, Chat vẫn ở AGY. Đổi model chat tại **Settings → Models → In Use → Chat**.

### 3.3. Fast Voice (không cần key, chạy với AGY)

**Settings → Voice Interaction → Fast Voice**: iOS tự nhận giọng nói ngay trên máy (*On-Device Dictation*, cần quyền **Microphone** và **Speech Recognition**), gửi chữ cho model chat (AGY Bridge), rồi đọc câu trả lời bằng giọng của iOS. Soniox và Bailian đã bị bỏ khỏi bản này.
