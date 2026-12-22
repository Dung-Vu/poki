import SwiftUI
import UIKit
import XCTest
import UserNotifications
@testable import Poki

@MainActor
final class LanguageTests: XCTestCase {
    private var preference = "system"
    private var routingSnapshot: DefaultsSnapshot?
    private let routingKeys = ["chat.provider", "chat.customURL", "chat.customModel", "custom.providers", "chat.customProvider", "chat.model.custom"]

    override func setUp() async throws {
        preference = AppLocalization.shared.preference
        routingSnapshot = DefaultsSnapshot(keys: routingKeys)
    }

    override func tearDown() async throws {
        AppLocalization.shared.preference = preference
        routingSnapshot?.restore()
        routingSnapshot = nil
    }

    func testEachDeclaredLanguageIsOfferedExactlyOnce() throws {
        let declared = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleLocalizations") as? [String])
        XCTAssertFalse(declared.isEmpty)
        for language in declared where language != "Base" {
            XCTAssertEqual(AppLocalization.languages.filter { $0 == language }.count, 1, language)
        }
        XCTAssertFalse(AppLocalization.languages.contains("Base"))
    }

    func testSystemMatchingAndUnsupportedPreferenceFallback() {
        let supported = ["en", "zh-Hans", "zh-Hant"]
        XCTAssertEqual(AppLocalization.resolve("system", supported: supported, preferred: ["zh-Hant-TW"]), "zh-Hant")
        XCTAssertEqual(AppLocalization.resolve("removed-language", supported: supported, preferred: ["zh-Hans-CN"]), "zh-Hans")
        XCTAssertEqual(AppLocalization.resolve("system", supported: supported, preferred: ["fr-FR"]), "en")
        XCTAssertEqual(AppLocalization.resolve("en", supported: supported, preferred: ["zh-Hans"]), "en")
        XCTAssertEqual(AppLocalization.resolve("system", supported: supported + ["ar"], preferred: ["ar-SA"]), "ar")
        AppLocalization.shared.preference = AppLocalization.system
        XCTAssertEqual(AppLocalization.language, Bundle.main.preferredLocalizations.first)
    }

    func testResourcesStatusFontsAndSharedPreferenceChangeTogether() {
        let cases: [(String, String, String, AppLanguage)] = [
            ("en", "General", "Ready", .english),
            ("vi", "Cài đặt chung", "Sẵn sàng", .english),
        ]
        for (language, general, ready, appLanguage) in cases {
            AppLocalization.shared.preference = language
            XCTAssertEqual(AppLocalization.text("General"), general)
            XCTAssertEqual(StatusWord.ready.text, ready)
            XCTAssertEqual(AppLocalization.bundle.localizedString(forKey: "General", value: nil, table: nil), general)
            XCTAssertEqual(AppLanguage.current, appLanguage)
            XCTAssertTrue(Typeface.usesAllo)
            XCTAssertTrue(ActivityTheme.usesAllo)
            XCTAssertEqual(UserDefaults.standard.string(forKey: AppLocalization.key), language)
            XCTAssertEqual(SharedContainer.defaults.string(forKey: "effectiveUILanguage"), language)
            XCTAssertEqual(AppLocalization.locale.region, Locale.current.region)
        }
    }

    func testSplitViewStartupErrorsFollowTheSelectedLanguage() {
        AppLocalization.shared.preference = "en"
        XCTAssertEqual(ChatModel.splitViewPlanningMessage,
                       "Poki couldn't determine whether to use Split View. Try sending the task again.")
        let english = ChatModel.splitViewSetupMessage("com.apple.mobilesafari", "com.apple.mobilenotes")
        XCTAssertTrue(english.hasPrefix("Open Safari and Notes together"), english)

        AppLocalization.shared.preference = "vi"
        XCTAssertEqual(ChatModel.splitViewPlanningMessage, "Poki không thể xác định liệu có nên dùng Split View hay không. Thử gửi lại tác vụ.")
        let vietnamese = ChatModel.splitViewSetupMessage("com.apple.mobilesafari", "com.apple.mobilenotes")
        XCTAssertTrue(vietnamese.contains("Safari và Notes"), vietnamese)
    }

    func testKnownAppNamesFollowTheSelectedLanguage() {
        for (language, expected) in [("en", "Notes"), ("vi", "Notes")] {
            AppLocalization.shared.preference = language
            XCTAssertEqual(AppName.display("com.apple.mobilenotes"), expected)
            XCTAssertEqual(AppName.display("My Reader"), "My Reader")
            XCTAssertNil(AppName.display("org.example.unlisted"))
        }
    }

    func testDefaultShortcutCacheRefreshesWithoutChangingStoredRequests() {
        let store = HomeShortcutStore()
        AppLocalization.shared.preference = "en"
        store.refresh(sessions: [], routines: [])
        let english = store.shortcuts.map(\.text)
        AppLocalization.shared.preference = "vi"
        store.refresh(sessions: [], routines: [])
        XCTAssertNotEqual(store.shortcuts.map(\.text), english)
        XCTAssertTrue(store.shortcuts.contains { $0.text == "Nhắn nhóm là tôi đến muộn" })
    }

    func testComposerNavigationTitlesFollowPokiLanguageInRetainedStacks() async throws {
        let app = TestAppFactory.makeApp()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let cases: [(AnyView, String, String, String)] = [
            (AnyView(NavigationStack(path: .constant([true])) {
                Text("Settings")
                    .navigationDestination(for: Bool.self) { _ in ComposerSettingsView() }
            }), "Input Field", "Ô nhập liệu", "Ô nhập liệu"),
            (AnyView(ComposerTaskSettings(kind: .model, previewSelection: .constant(nil),
                                         openModelSetup: {})), "Model", "Mô hình", "Mô hình"),
        ]

        for (screen, english, simplified, traditional) in cases {
            AppLocalization.shared.preference = "vi"
            let window = UIWindow(windowScene: scene)
            // Keep the host locale English to exercise a language mismatch at the navigation bridge.
            let host = UIHostingController(rootView: screen.environment(app).environment(\.locale, Locale(identifier: "en")))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                previousWindow?.makeKey()
            }

            await assertNavigationTitle(simplified, in: window, screen: english)
            AppLocalization.shared.preference = "vi"
            await assertNavigationTitle(traditional, in: window, screen: english)
            AppLocalization.shared.preference = "en"
            await assertNavigationTitle(english, in: window, screen: english)
            XCTAssertTrue(window.rootViewController === host)
        }
    }

    private func assertNavigationTitle(_ expected: String, in window: UIWindow, screen: String,
                                       file: StaticString = #filePath, line: UInt = #line) async {
        func navigationTitle(in view: UIView) -> String? {
            if let bar = view as? UINavigationBar { return bar.topItem?.title }
            return view.subviews.lazy.compactMap { navigationTitle(in: $0) }.first
        }

        let deadline = Date().addingTimeInterval(2)
        repeat {
            window.layoutIfNeeded()
            if navigationTitle(in: window) == expected { return }
            try? await Task.sleep(for: .milliseconds(25))
        } while Date() < deadline
        XCTAssertEqual(navigationTitle(in: window), expected, screen, file: file, line: line)
    }

    func testLanguageSurvivesSettingsVaultRestoration() throws {
        let backup = try Keychain.read("settings.v1")
        defer {
            if let backup { try? Keychain.write(backup, account: "settings.v1") }
            else { Keychain.delete("settings.v1") }
        }
        AppLocalization.shared.preference = "zh-Hant"
        SettingsVault.save()
        UserDefaults.standard.removeObject(forKey: AppLocalization.key)
        SettingsVault.restore()
        XCTAssertEqual(UserDefaults.standard.string(forKey: AppLocalization.key), "zh-Hant")
    }

    func testNotificationActionsRefreshWithLanguageWithoutChangingTheirMeaning() async throws {
        let center = UNUserNotificationCenter.current()
        let original = await center.notificationCategories()
        defer { center.setNotificationCategories(original) }
        AppLocalization.shared.preference = "vi"
        ApprovalNotice.registerActions()
        let categories = await center.notificationCategories()
        let actions = try XCTUnwrap(categories.first { $0.identifier == ApprovalNotice.category }).actions
        let allow = try XCTUnwrap(actions.first { $0.identifier == ApprovalNotice.allow })
        XCTAssertEqual(allow.title, "Cho phép")
        XCTAssertTrue(allow.options.contains(.authenticationRequired))
        XCTAssertTrue(actions.first { $0.identifier == ApprovalNotice.deny }?.options.contains(.destructive) == true)
    }

    func testLanguageRefreshPreservesApprovalAndActivityState() throws {
        let activity = ActivityController()
        let ask = PendingApproval(id: "language-test", app: "Notes", summary: "Original task", reason: "raw reason", expires: .distantFuture)
        activity.update { state in
            state.phase = .approval
            state.approval = ask
            state.headline = "Original task"
            state.plan = .init(steps: ["Original step"], current: 1)
            state.stepCount = 3
        }
        let before = activity.state
        AppLocalization.shared.preference = "vi"
        activity.languageChanged()
        var expected = before
        expected.uiLanguage = "vi"
        XCTAssertEqual(activity.state, expected)
        XCTAssertEqual(try TestJSON.roundTrip(before), before)
    }

    func testUntouchedIntroductionUpdatesWithoutReplacingEntriesOrSession() {
        let app = TestAppFactory.makeApp()
        let chat = ChatModel(app: app)
        AppLocalization.shared.preference = "en"
        chat.newConversation()
        let before = chat.entries
        let session = chat.sessionID
        AppLocalization.shared.preference = "vi"
        chat.languageChanged()
        XCTAssertEqual(chat.sessionID, session)
        XCTAssertEqual(chat.entries.map(\.id), before.map(\.id))
        XCTAssertEqual(chat.entries.map(\.at), before.map(\.at))
        XCTAssertNotEqual(chat.entries[1].kind, before[1].kind)
    }

    /// A local scripted endpoint exercises the real request path. No provider or physical input.
    func testSwitchingDuringRequestKeepsRoutingTaskAndRecordedContent() async throws {
        let server = try FakeCompletions(replies: [FakeCompletions.text("Original model reply")])
        ModelKeys.customURL = "http://127.0.0.1:\(server.port)/v1"
        ModelKeys.customModel = "fake-model"
        ModelKeys.selectedProvider = .custom
        let app = TestAppFactory.makeApp()
        app.inProcessReadyForProbe()
        let chat = ChatModel(app: app, kind: .handoff, requester: "Test agent")
        let identity = chat.sessionID
        chat.send("Original user request")
        XCTAssertTrue(chat.running)
        let original = chat.entries
        AppLocalization.shared.preference = "zh-Hant"
        app.languageChanged()
        chat.languageChanged()
        XCTAssertTrue(chat.running)
        XCTAssertEqual(chat.entries, original)
        XCTAssertEqual(chat.sessionID, identity)
        XCTAssertEqual(ModelKeys.selectedProvider, .custom)
        XCTAssertEqual(ModelKeys.customModel, "fake-model")
        let deadline = ContinuousClock.now + .seconds(15)
        while chat.running, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(chat.running)
        XCTAssertEqual(server.requests.count, 1)
        let completed = chat.entries
        XCTAssertTrue(completed.contains { $0.kind == .poki("Original model reply") })
        AppLocalization.shared.preference = "en"
        chat.languageChanged()
        XCTAssertEqual(chat.entries, completed)
    }

    func testDiskImageDownloadFailureMessageFollowsTheSelectedLanguage() async throws {
        let directory = AppFiles.ddiDirectory
        let support = AppFiles.support
        let manager = FileManager.default
        let backup = directory.appendingPathExtension("language-test-backup")
        let existed = manager.fileExists(atPath: directory.path)
        if existed { try manager.moveItem(at: directory, to: backup) }
        try? manager.removeItem(at: support.appendingPathComponent("ddi.partial"))
        let originalPermissions = (try? manager.attributesOfItem(atPath: support.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        defer {
            try? manager.setAttributes([.posixPermissions: originalPermissions], ofItemAtPath: support.path)
            try? manager.removeItem(at: directory)
            if existed { try? manager.moveItem(at: backup, to: directory) }
        }
        // Deny creating `ddi.partial` under Application Support/Poki so `download()` fails offline.
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: support.path)

        let expected: [(String, String)] = [
            ("vi", "Không thể tải về ảnh đĩa nhà phát triển. Hãy đảm bảo mạng của bạn truy cập được GitHub (bật proxy hoặc VPN toàn cục), rồi chạm vào Tải lại. Bạn cũng có thể ghi ảnh đĩa này từ Poki Setup trên máy tính."),
            ("en", "Failed to download the developer disk image. Make sure your network can reach GitHub (turn on a proxy or a global VPN), then tap Download Again. You can also write it from Poki Setup on your computer."),
        ]
        for (language, text) in expected {
            AppLocalization.shared.preference = language
            let store = DiskImageStore(verifySynchronously: true)
            await store.download()
            XCTAssertEqual(store.state, .failed(text), language)
        }
    }
}
