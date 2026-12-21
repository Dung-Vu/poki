import Foundation

/// One-tap configuration link for a local or Tailscale AGY Bridge (`poki://agy-bridge?...`).
///
/// Format:
/// `poki://agy-bridge?url=http%3A%2F%2Fmy-mac.local%3A8792%2Fv1&backup=http%3A%2F%2F100.x.x.x%3A8792%2Fv1&model=gemini-4-hydrogen-low&token=<secret>`
///
/// The token is kept out of logs and saved only to the iPhone Keychain after the owner confirms
/// the link in `LinkAskAlert` (or scans it directly with Poki's scanner).
struct AgyBridgeLink: Equatable, Sendable {
    static let defaultName = "AGY Bridge"
    static let defaultModel = "gemini-4-hydrogen-low"
    static let minimumTokenLength = 16
    /// Deterministic provider ID so tapping a fresh link updates AGY Bridge in place without duplicates.
    static let providerID = UUID(uuidString: "A67B1D6E-8792-4A67-B1D6-000000008792")!

    let name: String
    let primaryURL: String
    let backupURLs: [String]
    let model: String
    let token: String

    /// Safe host summary for confirmation alerts and logs (never contains the token).
    var hostSummary: String {
        let primaryHost = URL(string: primaryURL)?.host ?? primaryURL
        if let backup = backupURLs.first, let backupHost = URL(string: backup)?.host, backupHost != primaryHost {
            return "\(primaryHost) (\(backupHost))"
        }
        return primaryHost
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == "poki",
              url.host()?.lowercased() == "agy-bridge",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return nil
        }

        func firstValue(_ key: String) -> String? {
            items.first { $0.name == key }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let rawPrimary = firstValue("url"),
              let normalizedPrimary = Self.validatedAddress(rawPrimary) else {
            return nil
        }

        guard let rawToken = firstValue("token"),
              rawToken.count >= Self.minimumTokenLength,
              !rawToken.contains(where: \.isNewline) else {
            return nil
        }

        let rawModel = firstValue("model").flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultModel
        guard Self.isValidModelID(rawModel) else { return nil }

        let rawName = firstValue("name").flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultName
        let safeName = String(rawName.prefix(48))

        var backups: [String] = []
        var seen: Set<String> = [normalizedPrimary]
        for item in items where item.name == "backup" {
            guard let value = item.value else { continue }
            for piece in value.split(separator: ",") {
                let candidate = String(piece).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !candidate.isEmpty,
                      let normalized = Self.validatedAddress(candidate),
                      seen.insert(normalized).inserted else { continue }
                backups.append(normalized)
            }
        }

        self.name = safeName
        self.primaryURL = normalizedPrimary
        self.backupURLs = backups
        self.model = rawModel
        self.token = rawToken
    }

    /// Saves AGY Bridge as a Chat Completions custom provider, stores its token in Keychain,
    /// and selects it as the active chat provider + model.
    @MainActor
    @discardableResult
    static func apply(_ link: AgyBridgeLink, storage: PokiStorage = .live) throws -> CustomProvider {
        let existing = CustomProviders.provider(Self.providerID, storage: storage)
            ?? CustomProviders.all(in: storage).first { $0.name.caseInsensitiveCompare(link.name) == .orderedSame }
        let id = existing?.id ?? Self.providerID
        var endpoints = [CustomEndpoint(url: link.primaryURL, api: .chatCompletions)]
        endpoints.append(contentsOf: link.backupURLs.map { CustomEndpoint(url: $0, api: .chatCompletions) })

        var provider = existing ?? CustomProvider(id: id)
        provider.name = link.name
        provider.endpoints = endpoints
        provider.model = link.model
        // AGY CLI embeds reasoning effort in the model slug (e.g. gemini-4-hydrogen-low).
        provider.reasoning = false
        provider.liveVoice = false

        let saved = CustomProviders.upsert(provider, storage: storage)
        try CustomProviders.saveKey(link.token, for: saved.id, storage: storage)
        storage.defaults.set(saved.id.uuidString, forKey: CustomProviders.selectedKey)
        ModelKeys.setSelectedProvider(.custom, in: storage)
        ModelKeys.setSelectedModel(CustomProviders.choiceID(saved.id, saved.model), in: storage)
        return saved
    }

    static func isValidModelID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 81, let first = id.first, first.isASCII, first.isLetter || first.isNumber else {
            return false
        }
        return id.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-")
        }
    }

    /// Allows HTTPS anywhere, or plain HTTP only on loopback, `.local`, RFC1918 LAN, or Tailscale (`100.64.0.0/10` / `*.ts.net`).
    static func validatedAddress(_ raw: String) -> String? {
        let normalized = ModelCatalog.normalizedAddress(raw)
        guard !normalized.isEmpty,
              let components = URLComponents(string: normalized),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if scheme == "https" { return normalized }
        guard scheme == "http", isPrivateOrLocalHost(host) else { return nil }
        return normalized
    }

    private static func isPrivateOrLocalHost(_ host: String) -> Bool {
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if bare == "localhost" || bare == "::1" || bare.hasSuffix(".local") || bare.hasSuffix(".ts.net") {
            return true
        }
        let octets = bare.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        let (a, b) = (octets[0], octets[1])
        if a == 127 || a == 10 { return true }
        if a == 192 && b == 168 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        // Tailscale CGNAT (100.64.0.0/10)
        if a == 100 && (64...127).contains(b) { return true }
        return false
    }
}
