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

### Cách A: Cài bằng Poki Setup (Mac/Windows)

1. Tải **Poki Setup** (`.dmg` cho macOS hoặc `.exe` cho Windows) từ bản phát hành mới nhất (xem [`desktop/README.md`](../desktop/README.md)).
2. Giải nén artifact `PokiExternal-unsigned` sao cho **`PokiExternal.ipa` và `Poki-signing.zip` nằm trong cùng một thư mục**.
3. Cắm iPhone qua cáp USB, mở khóa và nhấn **Trust**, đăng nhập **Apple Account** trước (qua giao diện Poki Setup hoặc CLI `login`), sau đó chọn một trong hai cách:
   - **Qua giao diện Poki Setup**: Đăng nhập GitHub tại **Developer → GitHub Account** để mở khóa mục **Test Builds**, rồi vào **Developer → Test Builds → Install IPA File** (`Install IPA File…` trên Windows) → chọn `PokiExternal.ipa` (Poki Setup tự nhận `Poki-signing.zip` nằm cạnh).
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

## 3. Cấu hình Google Gemini

### 3.1. Tạo Gemini API Key

- Tạo API key (bắt đầu bằng `AIza…`) tại [Google AI Studio](https://aistudio.google.com).
- Gói miễn phí hoạt động ngay (có giới hạn TPM; dữ liệu free tier có thể được Google dùng để cải thiện sản phẩm). Gói **Google AI Pro / Ultra** bao gồm hạn mức credit API hàng tháng trong AI Studio (paid tier không dùng dữ liệu để huấn luyện mô hình).

### 3.2. Chat, Vision & Decisions trên app iOS (Gemini tích hợp sẵn)

1. Mở Poki → mở ngăn hội thoại → **Settings → Models → Add Provider → Gemini**.
2. Dán Gemini API key (`AIza…`) → nhấn **Test Connection** → **Save**. Key được lưu trong Keychain trên iPhone và chỉ gửi trực tiếp tới Google.
3. Poki tự chọn Gemini cho Chat, bật sẵn các model đa phương thức đọc ảnh màn hình (như `gemini-4-hydrogen`, `gemini-4-carbon`, `gemini-3.8-flash`; ngoài ra có `gemini-4-argon` và tự tải thêm danh sách model khả dụng từ `/v1beta/models`).
4. Vào **Settings → Models → In Use** để chọn model riêng cho **Chat**, **Voice**, và **Decisions** (hoặc bấm vào **Gemini** trong danh sách Providers để bật/tắt từng model).

### 3.3. Standard Voice — Gemini Live (đàm thoại hai chiều thời gian thực)

- Khi bạn lưu Gemini API key (và chưa chọn nhà cung cấp Live Voice khác), Poki tự động kích hoạt **Gemini Live**.
- Vào **Settings → Voice Interaction** → chọn **Standard Voice**:
  - **Voice Model**: chọn `Gemini 4 Live` (`gemini-4-live`), `Gemini 3.8 Live` (`gemini-3.8-live`) hoặc các model hỗ trợ `bidiGenerateContent` được phát hiện từ key của bạn.
  - **Playback Voice**: chọn giọng phản hồi của Gemini.
- Nếu kết nối báo lỗi `429` (giới hạn tốc độ/quota) hoặc `1008` (từ chối phiên), hãy kiểm tra quyền truy cập model hoặc trạng thái billing/credit trên Google AI Studio.

### 3.4. Fast Voice (nhận diện giọng nói tức thì + thực thi bằng Gemini)

Vào **Settings → Voice Interaction** → chọn **Fast Voice**:

- **Transcription**:
  - Chọn **System Dictation** (*On-Device Dictation*): nhận diện giọng nói hoàn toàn trên iPhone, **không cần thêm API key** (yêu cầu cấp quyền **Microphone** & **Speech Recognition**, và đã tải gói ngôn ngữ Dictation tương ứng trong Cài đặt iOS).
  - Hoặc chọn **Soniox** / **Alibaba Cloud Bailian** nếu muốn dùng STT đám mây (nhập API key riêng tại mục này).
- **Execution Model**: chọn model Gemini phản hồi nhanh (`Gemini 4 Hydrogen`, `Gemini 4 Carbon`, hoặc `Gemini 3.8 Flash` — Poki tự chọn mức suy luận thấp nhất mà model hỗ trợ để tối ưu độ trễ lệnh thoại).

### 3.5. Custom Endpoint (Proxy / Gateway tương thích OpenAI cho Gemini)

Nếu bạn cần đi qua proxy/gateway (như LiteLLM, Cloudflare AI Gateway, server nội bộ) hoặc muốn gọi **endpoint tương thích OpenAI của Gemini**:

1. Vào **Settings → Models → Add Provider → Custom Endpoint**.
2. Điền thông tin:
   - **Name**: tên hiển thị tùy chọn (ví dụ `Gemini OpenAI Proxy`).
   - **Address**: URL gốc, ví dụ `https://generativelanguage.googleapis.com/v1beta/openai` hoặc `https://<proxy-cua-ban>/v1`.
   - **API**: chọn **Chat Completions** (hoặc để **Automatic**). Có thể thêm **Backup Addresses** để tự chuyển dự phòng khi địa chỉ chính không phản hồi.
   - **Key**: dán API key tương ứng → nhấn **Test Connection** → **Save**, sau đó chọn model từ danh sách hoặc nhập model ID thủ công.
3. *Lưu ý*: Custom Endpoint dùng cho **Chat** (và Live Voice chỉ khi endpoint hỗ trợ OpenAI Realtime API). Mục **Decisions** chỉ sử dụng các provider tích hợp (như **Gemini** native hoặc **Local**).

### 3.6. Chạy Poki Agent CLI với Gemini (`agent/`)

Trên máy Mac (Node.js 24+), cài phụ thuộc và khởi động MCP daemon ở một cửa sổ Terminal:

```sh
./bin/setup
npm ci --prefix agent

export POKI_MCP_STATE_DIR="$PWD/agent/.runtime/mcp"
node src/daemon.mjs --port 0
```

Ở cửa sổ Terminal thứ hai (cùng `POKI_MCP_STATE_DIR`), thiết lập biến môi trường Gemini — luôn đặt qua biến môi trường, không ghi key vào file cấu hình hay git:

```sh
export PATH="$PWD/bin:$PATH"
export POKI_MCP_STATE_DIR="$PWD/agent/.runtime/mcp"
export POKI_AGENT_AUTH=gemini
export GEMINI_API_KEY='<your-gemini-api-key>'    # hoặc GOOGLE_API_KEY
# Mặc định là gemini-3.8-flash; có thể ghi đè qua POKI_AGENT_MODEL hoặc --model (vd. gemini-2.5-flash, gemini-3.1-pro-preview, gemini-4-argon)
export POKI_AGENT_MODEL='gemini-3.8-flash'
# Tùy chọn: chỉ chấp nhận endpoint chính thức của Google Gemini (v1beta/v1/v1alpha) hoặc loopback HTTP cục bộ (127.0.0.1 / localhost / [::1])
# export GEMINI_BASE_URL='https://generativelanguage.googleapis.com/v1beta'

poki status
poki 'Mở Settings và đọc phiên bản iOS.'
```

> Khi không đặt `POKI_AGENT_AUTH` và `OPENAI_API_KEY`, chỉ cần đặt `GEMINI_API_KEY` (hoặc `GOOGLE_API_KEY`) là Poki Agent tự chọn chế độ `gemini`. Cấu hình kênh (`imessage.json`, `telegram.json`) cũng hỗ trợ `"auth": "gemini"` (key vẫn giữ trong biến môi trường). Chi tiết thêm xem tại [`agent/README.md`](../agent/README.md).
