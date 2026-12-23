import AVFoundation
import Foundation
import NaturalLanguage

/// The language Poki listens for in Fast Voice and dictation. It is separate from the interface language:
/// the owner can read Poki in English and speak Vietnamese.
enum SpokenLanguage: String, CaseIterable, Identifiable {
    case automatic
    case vietnamese = "vi-VN"
    case english = "en-US"

    /// Under the `voice.` prefix, so SettingsVault keeps it across re-signs.
    static let key = "voice.spokenLanguage"

    var id: String { rawValue }

    static func selected(in storage: PokiStorage = .live) -> SpokenLanguage {
        storage.defaults.string(forKey: key).flatMap(SpokenLanguage.init(rawValue:)) ?? .automatic
    }

    static func select(_ language: SpokenLanguage, in storage: PokiStorage = .live) {
        storage.defaults.set(language.rawValue, forKey: key)
        if storage.defaults === UserDefaults.standard { SettingsVault.save() }
    }

    /// Automatic listens for Vietnamese when Poki or the iPhone uses it: `Locale.current` alone reports
    /// English on an iPhone whose region is Vietnam while Poki shows English.
    static func locale(
        in storage: PokiStorage = .live,
        appLanguage: String = AppLocalization.language,
        preferredLanguages: [String] = Locale.preferredLanguages,
        current: Locale = .current
    ) -> Locale {
        switch selected(in: storage) {
        case .vietnamese, .english:
            return Locale(identifier: selected(in: storage).rawValue)
        case .automatic:
            let speaksVietnamese = ([appLanguage] + preferredLanguages).contains {
                $0.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first == "vi"
            }
            return speaksVietnamese ? Locale(identifier: SpokenLanguage.vietnamese.rawValue) : current
        }
    }
}

/// How fast Fast Voice reads its answers. iOS's own pace is slow for Vietnamese, so Fast is the default.
enum SpeakingSpeed: String, CaseIterable, Identifiable {
    case normal, fast, veryFast

    /// Under the `voice.` prefix, so SettingsVault keeps it across re-signs.
    static let key = "voice.speakingSpeed"

    var id: String { rawValue }

    /// On iOS's 0...1 scale, which is not linear: the Vietnamese voice says the same sentence about 1.4 times
    /// faster at 0.57 and 1.7 times faster at 0.62 than at the system's 0.5.
    var rate: Float {
        switch self {
        case .normal: AVSpeechUtteranceDefaultSpeechRate
        case .fast: 0.57
        case .veryFast: 0.62
        }
    }

    static func selected(in storage: PokiStorage = .live) -> SpeakingSpeed {
        storage.defaults.string(forKey: key).flatMap(SpeakingSpeed.init(rawValue:)) ?? .fast
    }

    static func select(_ speed: SpeakingSpeed, in storage: PokiStorage = .live) {
        storage.defaults.set(speed.rawValue, forKey: key)
        if storage.defaults === UserDefaults.standard { SettingsVault.save() }
    }
}

/// Phrases the on-device recognizer is told to expect: the commands Fast Voice takes and the names of the
/// owner's apps, which are not in its Vietnamese vocabulary ("Mở Zalo" was heard as "Nói Zalo").
enum SpokenHints {
    /// Apple's limit for one request.
    static let limit = 100
    private static let commands = [
        "mở", "vào", "tìm", "tìm kiếm", "bấm vào", "phát video", "quay lại", "trang trước",
        "cuộn xuống", "cuộn lên", "dừng lại", "về màn hình chính",
    ]

    /// `installed`: the Home Screen names of the owner's apps; empty until the phone's list was read.
    static func phrases(for locale: Locale, installed: [String] = DynamicApps.userApps.map(\.name)) -> [String] {
        let vietnamese = locale.language.languageCode?.identifier == "vi"
        let onPhone = Set(installed.map { $0.lowercased() })
        // Apps Poki knows come first: they are the everyday ones.
        let known = (KnownApps.vietnam + KnownApps.english).map(\.english)
            .filter { onPhone.isEmpty || onPhone.contains($0.lowercased()) }
        // Long names ("Shopee: Mua Sắm Online") are never said whole.
        let names = (known + installed).filter { $0.count > 1 && $0.split(separator: " ").count <= 3 }
        var seen: Set<String> = [], out: [String] = []
        func add(_ phrase: String) {
            if out.count < limit, seen.insert(phrase.lowercased()).inserted { out.append(phrase) }
        }
        if vietnamese {
            commands.forEach(add)
            names.prefix(30).forEach { add("mở \($0)") }
        }
        names.forEach(add)
        return out
    }
}

@MainActor
protocol FastVoiceSpeaking: AnyObject {
    /// True while the answer plays and for a moment after, so the microphone does not hear it as a request.
    var isSpeaking: Bool { get }
    func speak(_ text: String)
    func stop()
}

/// Reads Fast Voice's answers out loud with the iPhone's own voice, through the talk's audio session.
@MainActor
final class SystemFastVoiceSpeaker: NSObject, FastVoiceSpeaking, AVSpeechSynthesizerDelegate {
    private static let echoTail: Duration = .milliseconds(350)

    private lazy var synthesizer: AVSpeechSynthesizer = {
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        return synthesizer
    }()
    private let storage: PokiStorage
    private var current: ObjectIdentifier?
    var isSpeaking: Bool { current != nil }

    init(storage: PokiStorage = .live) { self.storage = storage }

    func speak(_ text: String) {
        stop()
        let utterance = utterance(for: text)
        current = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
    }

    func utterance(for text: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.voice(for: Self.voiceLanguage(for: text))
        utterance.rate = SpeakingSpeed.selected(in: storage).rate
        return utterance
    }

    func stop() {
        guard current != nil else { return }
        current = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    /// The voice follows the answer, not the interface: Linh reads Vietnamese even in an English Poki.
    nonisolated static func voiceLanguage(for text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.vietnamese, .english]
        recognizer.processString(text)
        return recognizer.dominantLanguage == .vietnamese
            ? SpokenLanguage.vietnamese.rawValue : AVSpeechSynthesisVoice.currentLanguageCode()
    }

    /// iOS falls back to the compact Vietnamese voice even after a better one is downloaded, so pick the best.
    private static func voice(for language: String) -> AVSpeechSynthesisVoice? {
        guard language == SpokenLanguage.vietnamese.rawValue else { return AVSpeechSynthesisVoice(language: language) }
        return AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language }
            .max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: language)
    }

    private func finished(_ utterance: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.echoTail)
            guard let self, self.current == utterance else { return }
            self.current = nil
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(id) }
    }
}
