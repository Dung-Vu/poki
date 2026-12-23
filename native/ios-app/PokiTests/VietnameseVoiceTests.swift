import AVFoundation
import Foundation
import PiSwiftAgent
import PiSwiftAI
import PokiCore
import XCTest
@testable import Poki

/// Voice for an owner who has only a chat model and speaks Vietnamese.
@MainActor
final class VietnameseVoiceTests: XCTestCase {
    private var isolated: IsolatedTestStorage!
    private var storage: PokiStorage { isolated.storage }

    override func setUp() async throws { isolated = try IsolatedTestStorage(prefix: "vietnamese-voice") }
    override func tearDown() async throws { try? isolated.tearDown() }

    private func useChatModel() throws {
        let link = "poki://agy-bridge?url=http%3A%2F%2Fmy-mac.local%3A8792%2Fv1&token=aaaa1111bbbb2222cccc3333"
        try AgyBridgeLink.apply(XCTUnwrap(AgyBridgeLink(url: XCTUnwrap(URL(string: link)))), storage: storage)
    }

    func testAChatModelAloneIsEnoughToTalk() throws {
        try useChatModel()
        let voice = VoiceHarness(storage: storage, setDefaultBridge: false).voice
        XCTAssertNil(FastVoiceSettings.chosen(in: storage))
        XCTAssertTrue(voice.fastVoiceEnabled)
        XCTAssertTrue(voice.canTalkLive, "Tapping Talk must not ask for a voice key")

        voice.selectMode(fast: false)
        XCTAssertFalse(voice.fastVoiceEnabled, "The owner's own choice wins")
        XCTAssertFalse(voice.canTalkLive)
    }

    func testAGeminiKeyWithLiveVoiceOnKeepsStandardVoice() throws {
        try useChatModel()
        try ModelKeys.save("test-gemini-key", for: .gemini, storage: storage)
        VoiceDirect.set(.gemini, on: true, storage: storage)
        XCTAssertFalse(FastVoiceSettings.isEnabled(in: storage))
        XCTAssertFalse(VoiceHarness(storage: storage, setDefaultBridge: false).voice.fastVoiceEnabled)
    }

    func testSpokenLanguageFollowsTheIPhoneUntilPicked() {
        let english = Locale(identifier: "en_VN")
        func heard(_ app: String, _ preferred: [String]) -> String {
            SpokenLanguage.locale(in: storage, appLanguage: app, preferredLanguages: preferred, current: english).identifier
        }
        XCTAssertEqual(heard("en", ["en-VN", "vi-VN"]), "vi-VN")
        XCTAssertEqual(heard("vi", ["en-US"]), "vi-VN")
        XCTAssertEqual(heard("en", ["en-US"]), "en_VN")
        SpokenLanguage.select(.english, in: storage)
        XCTAssertEqual(heard("vi", ["vi-VN"]), "en-US")
    }

    func testVietnameseCommandsOpenAppsWithoutTheModel() {
        XCTAssertEqual(FastVoiceFastPath.match("Mở máy tính"), .openApp(bundleID: "com.apple.calculator"))
        XCTAssertEqual(FastVoiceFastPath.match("mở ứng dụng ghi chú lên"), .openApp(bundleID: "com.apple.mobilenotes"))
        XCTAssertEqual(FastVoiceFastPath.match("Mở cài đặt."), .openApp(bundleID: "com.apple.Preferences"))
        XCTAssertEqual(FastVoiceFastPath.match("Mở Zalo"), .openApp(bundleID: "vn.com.vng.zingalo"))
        XCTAssertEqual(FastVoiceFastPath.match("mở MoMo lên"), .openApp(bundleID: "com.mservice.com.vn.MoMoTransfer"))
        XCTAssertEqual(FastVoiceFastPath.match("mở cài đặt pin"), .openSettingsPage(page: "battery"))
        XCTAssertEqual(FastVoiceFastPath.match("về màn hình chính"), .goHome)
        XCTAssertEqual(FastVoiceFastPath.match("quay lại"), .back)
        XCTAssertEqual(FastVoiceFastPath.match("cuộn xuống"), .scroll(direction: "up", distance: "scroll"))
        XCTAssertNil(FastVoiceFastPath.match("mở ghi chú rồi viết mua sữa"))
        XCTAssertNil(FastVoiceFastPath.match("mở cài đặt được không"))
        XCTAssertNil(FastVoiceFastPath.matchLeadingAppLaunch("mở lịch sử duyệt web"), "Lịch must not swallow lịch sử")
        XCTAssertEqual(FastVoiceFastPath.matchLeadingAppLaunch("mở ghi chú viết mua sữa")?.remainingGoal, "viết mua sữa")
        for stop in ["Dừng lại", "thôi", "Hủy đi."] {
            XCTAssertTrue(VoiceTaskRelationClassifier.isStopUtterance(stop), stop)
        }
        XCTAssertFalse(VoiceTaskRelationClassifier.isStopUtterance("mở ghi chú"))
    }

    /// The iPhone wrote "Nói Zalo" for the owner's "Mở Zalo".
    func testAMisheardOpenStillOpensTheNamedApp() {
        XCTAssertEqual(FastVoiceFastPath.match("Nói Zalo"), .openApp(bundleID: "vn.com.vng.zingalo"))
        XCTAssertEqual(FastVoiceFastPath.match("mỡ YouTube lên"), .openApp(bundleID: "com.google.ios.youtube"))
        XCTAssertNil(FastVoiceFastPath.match("nói chuyện với tôi"))
        XCTAssertNil(FastVoiceFastPath.match("nói Zalo là gì"))
        XCTAssertNil(FastVoiceFastPath.match("Mà độ"))
    }

    func testTheRecognizerIsToldTheOwnersAppNames() {
        let vietnamese = Locale(identifier: "vi-VN")
        let hints = SpokenHints.phrases(for: vietnamese, installed: ["Zalo", "Sổ Thu Chi", "Shopee: Mua Sắm Online Giá Rẻ"])
        for phrase in ["mở", "mở Zalo", "Zalo", "Sổ Thu Chi"] { XCTAssertTrue(hints.contains(phrase), phrase) }
        XCTAssertFalse(hints.contains("Grab"), "Only apps on the phone, once its list is known")
        XCTAssertFalse(hints.contains { $0.hasPrefix("Shopee:") })
        XCTAssertTrue(SpokenHints.phrases(for: vietnamese, installed: []).contains("mở Zalo"))
        XCTAssertFalse(SpokenHints.phrases(for: Locale(identifier: "en-US"), installed: ["Zalo"]).contains("mở"))
        let many = (0..<200).map { "App \($0)" }
        XCTAssertEqual(SpokenHints.phrases(for: vietnamese, installed: many).count, SpokenHints.limit)
    }

    func testAnAnswerIsHandedBackToBeSpoken() async {
        let model = PiSwiftAI.Model(id: "m", name: "m", api: .openAICompletions, provider: "test",
                                    baseUrl: "https://example.invalid/v1", reasoning: false, input: [.text],
                                    cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                                    contextWindow: 128_000, maxTokens: 4096)
        var reply = "done \"Còn trống 31 GB.\"\n"
        let actions = FastVoiceActions(
            tool: { _, _ in PokiCore.ToolAnswer(text: "app: Settings\n 1 Cell \"31 GB\" (10, 10)", jpeg: nil, isError: false) },
            resolveModel: { FastVoiceModelSelection(provider: .deepseek, model: model, thinkingLevel: .off, apiReasoning: nil) },
            streamTurn: { _, _, _, _ in
                AsyncStream { $0.yield(.textDelta(reply)); $0.yield(.done(.normal)); $0.finish() }
            })
        var events: [FastVoiceActionEvent] = []
        let outcome = await actions.run("còn trống bao nhiêu dung lượng") { events.append($0) }
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(events, [.answered("Còn trống 31 GB.")])

        reply = "done\n"
        events = []
        _ = await actions.run("bấm vào ô đầu tiên") { events.append($0) }
        XCTAssertEqual(events, [], "A finished action stays silent")
    }

    func testVietnameseAnswersUseAVietnameseVoice() {
        XCTAssertEqual(SystemFastVoiceSpeaker.voiceLanguage(for: "Máy của bạn còn trống 31 GB."), "vi-VN")
        XCTAssertNotEqual(SystemFastVoiceSpeaker.voiceLanguage(for: "You have 31 GB of free space left."), "vi-VN")
    }

    /// The owner found iOS's own pace too slow.
    func testAnswersAreReadFasterThanTheSystemPaceUntilTheOwnerPicksASpeed() {
        let speaker = SystemFastVoiceSpeaker(storage: storage)
        func rate() -> Float { speaker.utterance(for: "Máy của bạn còn trống 31 GB.").rate }
        let standard = rate()
        XCTAssertGreaterThan(standard, AVSpeechUtteranceDefaultSpeechRate)
        SpeakingSpeed.select(.veryFast, in: storage)
        XCTAssertGreaterThan(rate(), standard, "A new speed applies to the next answer")
        SpeakingSpeed.select(.normal, in: storage)
        XCTAssertEqual(rate(), AVSpeechUtteranceDefaultSpeechRate)
    }
}
