import Foundation
import Network
import os

/// Finds which of a Mac's plain-HTTP addresses answers right now, before a request is sent to it.
///
/// A `.local` name can point at an address that is gone: unplug the USB cable and iOS keeps the cable's
/// address for up to two minutes, and a request to it hangs until it times out. So each address gets a
/// bare TCP connection, started a moment apart, and the first to open wins. A `.local` name is also asked
/// over Wi-Fi alone, and at the address it last had there. Nothing is sent on these connections, so the
/// key and the owner's words only go to the address that answered.
struct AddressRace: Sendable {
    /// An open connection's numeric IPv4 address, when it has one.
    struct Opened: Equatable, Sendable { var ip: String? }
    struct Found: Equatable, Sendable {
        /// The place of the address among the ones asked for.
        var index: Int
        /// Where to send the request: for a `.local` name, the numeric address that just answered.
        var url: URL
    }

    typealias Connect = @Sendable (_ host: String, _ port: UInt16, _ wifiOnly: Bool) async -> Opened?

    var connect: Connect = AddressRace.open
    /// Between one address and the next, so the preferred one wins when it is healthy.
    var stagger: Duration = .milliseconds(250)
    /// Long enough for Tailscale to wake up, short enough to say so while the owner still waits.
    var limit: Duration = .seconds(4)
    var remembered: LastAddresses = .shared

    /// Only plain HTTP is raced: that is a Mac at home or on Tailscale, never a public service.
    static func applies(to urls: [URL]) -> Bool {
        guard let first = urls.first, urls.allSatisfy({ $0.scheme?.lowercased() == "http" }) else { return false }
        return urls.count > 1 || isLocalName(first.host)
    }

    static func isLocalName(_ host: String?) -> Bool { host?.lowercased().hasSuffix(".local") == true }

    private struct Candidate: Sendable {
        var index: Int
        var url: URL
        var host: String
        var wifiOnly = false
    }

    /// The first address to answer, or nil when none did within `limit`.
    func first(of urls: [URL]) async -> Found? {
        var candidates: [Candidate] = []
        for (index, url) in urls.enumerated() {
            guard let host = url.host else { continue }
            candidates.append(Candidate(index: index, url: url, host: host))
            guard Self.isLocalName(host) else { continue }
            candidates.append(Candidate(index: index, url: url, host: host, wifiOnly: true))
            if let last = remembered[host] { candidates.append(Candidate(index: index, url: url, host: last)) }
        }
        return await withTaskGroup(of: (found: Found?, expired: Bool).self) { group in
            for (turn, candidate) in candidates.enumerated() {
                group.addTask {
                    try? await Task.sleep(for: stagger * turn)
                    guard !Task.isCancelled,
                          let opened = await connect(candidate.host, UInt16(clamping: candidate.url.port ?? 80), candidate.wifiOnly)
                    else { return (nil, false) }
                    return (found(candidate, opened), false)
                }
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return (nil, true)
            }
            defer { group.cancelAll() }
            var left = candidates.count
            for await result in group {
                if let found = result.found { return found }
                left -= 1
                if result.expired || left == 0 { return nil }
            }
            return nil
        }
    }

    private func found(_ candidate: Candidate, _ opened: Opened) -> Found {
        guard let name = candidate.url.host, Self.isLocalName(name), let ip = opened.ip,
              var parts = URLComponents(url: candidate.url, resolvingAgainstBaseURL: false) else {
            return Found(index: candidate.index, url: candidate.url)
        }
        remembered[name] = ip
        parts.host = ip
        return Found(index: candidate.index, url: parts.url ?? candidate.url)
    }

    /// Opens a TCP connection and closes it again. nil when it was refused or the task was cancelled;
    /// any other trouble (no route yet, a name not found yet) keeps waiting for the network.
    static func open(host: String, port: UInt16, wifiOnly: Bool) async -> Opened? {
        guard let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let parameters = NWParameters.tcp
        if wifiOnly { parameters.requiredInterfaceType = .wifi }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<Opened?, Never>?>(initialState: nil)
        @Sendable func finish(_ opened: Opened?) {
            let continuation = waiting.withLock { held in
                defer { held = nil }
                return held
            }
            continuation?.resume(returning: opened)
            if continuation != nil { connection.cancel() }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting.withLock { $0 = continuation }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(Opened(ip: ipv4(connection.currentPath?.remoteEndpoint)))
                    case .waiting(.posix(.ECONNREFUSED)), .failed, .cancelled: finish(nil)
                    default: break
                    }
                }
                if Task.isCancelled { finish(nil) } else { connection.start(queue: .global(qos: .userInitiated)) }
            }
        } onCancel: {
            finish(nil)
        }
    }

    private static func ipv4(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(.ipv4(let address), _)? = endpoint else { return nil }
        // An address bound to an interface reads "169.254.1.2%en2".
        return "\(address)".split(separator: "%").first.map(String.init)
    }
}

/// The home-network address each `.local` name last answered at. A cable's own address (169.254.x.x)
/// ends with the cable, and any other kind is not a home network's, so neither is kept.
struct LastAddresses: Sendable {
    static let shared = LastAddresses(suite: nil)
    let suite: String?
    private static let key = "chat.lastLocalAddresses"
    private var defaults: UserDefaults { suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard }

    subscript(host: String) -> String? {
        get { (defaults.dictionary(forKey: Self.key) as? [String: String])?[host.lowercased()] }
        nonmutating set {
            guard let newValue, Self.isHomeNetwork(newValue), self[host] != newValue else { return }
            var all = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
            all[host.lowercased()] = newValue
            defaults.set(all, forKey: Self.key)
        }
    }

    static func isHomeNetwork(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 192 && parts[1] == 168)
    }
}
