import Foundation
import Network
import SwiftUI
import UIKit
import Vision
import XCTest
@testable import Poki

private final class LocalLoopbackMacServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "poki.tests.local-mac-server")
    private let readySemaphore = DispatchSemaphore(value: 0)
    private(set) var port: UInt16 = 0

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
    }

    func start() throws -> UInt16 {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state {
                self.port = self.listener.port?.rawValue ?? 0
                self.readySemaphore.signal()
            } else if case .failed = state {
                self.readySemaphore.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
        _ = readySemaphore.wait(timeout: .now() + 5)
        guard port > 0 else {
            throw NSError(domain: "LocalLoopbackMacServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to bind loopback port"])
        }
        return port
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, _ in
            guard let self else { return }
            var combined = buffer
            if let chunk { combined.append(chunk) }
            if let separator = combined.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = combined[..<separator.lowerBound]
                let headerText = String(decoding: headerData, as: UTF8.self)
                let contentLength = Self.parseContentLength(headerText)
                let bodyStart = separator.upperBound
                if combined.count - bodyStart >= contentLength {
                    let bodyData = combined[bodyStart..<(bodyStart + contentLength)]
                    let response = Self.buildResponse(headerText: headerText, bodyData: Data(bodyData))
                    connection.send(content: response, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                    return
                }
            }
            if isComplete {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: combined)
            }
        }
    }

    private static func parseContentLength(_ headerText: String) -> Int {
        for line in headerText.split(separator: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:"),
               let value = line.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces),
               let length = Int(value) {
                return length
            }
        }
        return 0
    }

    private static func buildResponse(headerText: String, bodyData: Data) -> Data {
        let requestLine = headerText.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = requestLine.split(separator: " ")
        let path = parts.count >= 2 ? String(parts[1]) : "/"
        let authHeader = headerText
            .split(separator: "\r\n")
            .first { $0.lowercased().hasPrefix("authorization:") }
            .map(String.init) ?? ""
        let json = TestJSON.decodeObjectIfPresent(bodyData) ?? [:]

        let status: Int
        let payload: [String: Any]
        if path == "/pair/exchange" {
            let code = json["code"] as? String ?? ""
            switch code {
            case "MACA-1111-1111":
                status = 200
                payload = [
                    "ok": true,
                    "token": "poki_0000000000000031.fixture-r101-mac-a",
                    "tokenId": "0000000000000031",
                    "label": "iPhone",
                    "macName": "Mac A",
                    "mcpPath": "/mcp",
                ]
            case "MACB-2222-2222":
                status = 200
                payload = [
                    "ok": true,
                    "token": "poki_0000000000000032.fixture-r101-mac-b",
                    "tokenId": "0000000000000032",
                    "label": "iPhone",
                    "macName": "Mac B",
                    "mcpPath": "/mcp",
                ]
            case "EXPD-9999-9999":
                status = 401
                payload = ["ok": false, "errorCode": "expired_code", "errorMessage": "Pairing code expired."]
            default:
                status = 401
                payload = ["ok": false, "errorCode": "invalid_code", "errorMessage": "Invalid pairing code."]
            }
        } else if path == "/mcp" {
            let method = json["method"] as? String ?? ""
            let id = json["id"] ?? 1
            if method == "initialize" {
                status = 200
                payload = [
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["protocolVersion": "2025-06-18", "capabilities": ["tools": [:]]],
                ]
            } else {
                var tools: [[String: Any]] = [["name": "list_mac_files"], ["name": "fetch_mac_file"]]
                if authHeader.contains("fixture-r101-mac-b") {
                    tools.append(["name": "transfer_latest_quote"])
                }
                status = 200
                payload = [
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["tools": tools],
                ]
            }
        } else {
            status = 404
            payload = ["error": "not_found"]
        }

        let responseBody = (try? TestJSON.encodeObject(payload)) ?? Data()
        let statusText = status == 200 ? "OK" : (status == 401 ? "Unauthorized" : "Not Found")
        let headers = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(responseBody.count)\r\nConnection: close\r\n\r\n"
        var raw = Data(headers.utf8)
        raw.append(responseBody)
        return raw
    }
}

@MainActor
private final class FakeBonjourBrowser: MacForwardServiceBrowsing {
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var isActive = false
    private var onEvent: (@MainActor (MacForwardDiscoveryEvent) -> Void)?

    func start(onEvent: @escaping @MainActor (MacForwardDiscoveryEvent) -> Void) {
        startCount += 1
        isActive = true
        self.onEvent = onEvent
        onEvent(.searching)
    }

    func stop() {
        guard isActive else { return }
        stopCount += 1
        isActive = false
        onEvent = nil
    }

    func emit(_ event: MacForwardDiscoveryEvent) {
        guard isActive else { return }
        onEvent?(event)
    }
}

@MainActor
final class MacPairingSettingsTests: XCTestCase {
    private var isolated: IsolatedTestStorage!
    private var hostLocalization: HostLocalizationSnapshot!
    private let host = TestWindowHost()

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolated = try IsolatedTestStorage(prefix: "mac-pairing-settings")
        hostLocalization = HostLocalizationSnapshot.capture()
    }

    override func tearDownWithError() throws {
        host.hide()
        hostLocalization?.restore()
        hostLocalization = nil
        try isolated?.tearDown()
        isolated = nil
        try super.tearDownWithError()
    }

    func testGeneratedInfoPlistDeclaresPokiCliBonjourAndRetainsExistingServices() throws {
        let services = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String],
            "Built Poki Info.plist must declare NSBonjourServices"
        )
        let required = [
            "_remotepairing-pairable-host._tcp",
            "_remotepairing-manual-pairing._tcp",
            "_remotepairing._tcp",
            "_poki._tcp",
            "_poki-cli._tcp",
        ]
        for service in required {
            XCTAssertTrue(
                services.contains(service),
                "NSBonjourServices must contain \(service); actual: \(services)"
            )
        }
    }

    func testPairingScannerAcceptsDefaultDeviceLinksAndFiltersMacPairingLinks() throws {
        let deviceLink = "poki://pairing?url=http%3A%2F%2F192.168.1.10%3A4000%2Fp.plist"
        let validMacLink = "poki://pair-mac?url=http%3A%2F%2F192.168.1.42%3A47210&code=K7P9-M2X4-N8Q3&name=Mac%20Studio"
        let validMacLinkWithMCP = "poki://pair-mac?url=https%3A%2F%2Fmac-studio.local%3A47210%2Fmcp&code=K7P9M2X4N8Q3"

        XCTAssertNotNil(PairingScanner.acceptedURL(from: deviceLink))
        XCTAssertNil(PairingScanner.acceptedURL(from: validMacLink))
        XCTAssertNil(PairingScanner.acceptedURL(from: "https://example.com"))

        XCTAssertNotNil(PairingScanner.acceptedURL(from: validMacLink, accepts: MacForwardPairingLink.isValidPairingURL))
        XCTAssertNotNil(PairingScanner.acceptedURL(from: validMacLinkWithMCP, accepts: MacForwardPairingLink.isValidPairingURL))

        let rejectedMacPayloads = [
            deviceLink,
            "https://example.com/pair-mac?url=http%3A%2F%2F192.168.1.42%3A47210&code=K7P9-M2X4-N8Q3",
            "poki://pair-mac?url=ftp%3A%2F%2F192.168.1.42%3A47210&code=K7P9-M2X4-N8Q3",
            "poki://pair-mac?url=http%3A%2F%2Fuser%3Apass%40192.168.1.42%3A47210&code=K7P9-M2X4-N8Q3",
            "poki://pair-mac?url=http%3A%2F%2F192.168.1.42%3A47210%3Ffoo%3D1&code=K7P9-M2X4-N8Q3",
            "poki://pair-mac?url=http%3A%2F%2F192.168.1.42%3A47210%2Fother&code=K7P9-M2X4-N8Q3",
            "poki://pair-mac?url=http%3A%2F%2F192.168.1.42%3A47210&code=ab",
            "poki://pair-mac?url=http%3A%2F%2F192.168.1.42%3A47210",
            "",
        ]
        for payload in rejectedMacPayloads {
            XCTAssertNil(
                PairingScanner.acceptedURL(from: payload, accepts: MacForwardPairingLink.isValidPairingURL),
                "Mac scanner must reject: \(payload)"
            )
        }
    }

    func testManualPairingValidatesEndpointNormalizesShortCodesAndPreservesInputOnFailure() async throws {
        let storage = isolated.storage
        let invalidAddresses = [
            "",
            "ftp://192.168.1.10:47210",
            "http://user:pass@192.168.1.10:47210",
            "http://192.168.1.10:47210?x=1",
            "http://192.168.1.10:47210#frag",
            "http://192.168.1.10:47210/not-mcp",
            "http://192.168.1.10:0",
            "mac-studio.local:47210",
        ]
        for address in invalidAddresses {
            if case .success = MacForwardPairingLink.validateEndpoint(from: address) {
                XCTFail("Manual endpoint validation must reject \(address)")
            }
        }
        for validAddress in ["http://192.168.1.10:47210", "https://mac-studio.local:47210/", "http://192.168.1.10:47210/mcp"] {
            if case .failure(let error) = MacForwardPairingLink.validateEndpoint(from: validAddress) {
                XCTFail("Manual endpoint validation must accept \(validAddress), got \(error)")
            }
        }

        XCTAssertEqual(try MacForwardPairingLink.normalizeManualCode("k7p9m2x4n8q3").get(), "K7P9-M2X4-N8Q3")
        XCTAssertEqual(try MacForwardPairingLink.normalizeManualCode("K7P9-M2X4-N8Q3").get(), "K7P9-M2X4-N8Q3")
        XCTAssertEqual(try MacForwardPairingLink.normalizeManualCode("K7P9 M2X4 N8Q3").get(), "K7P9-M2X4-N8Q3")

        let lock = NSLock()
        var behavior = "expired"
        var lastSubmittedCode: String?

        let transport = ScriptedMacTransport { request in
            if request.url.path() == "/pair/exchange" {
                lock.withLock { lastSubmittedCode = request.json?["code"] as? String }
                switch lock.withLock({ behavior }) {
                case "expired":
                    return ScriptedMacTransport.pairExchangeFailure(
                        url: request.url, errorCode: "expired_code", errorMessage: "Pairing code expired."
                    )
                case "used":
                    return ScriptedMacTransport.pairExchangeFailure(
                        url: request.url, errorCode: "code_already_used", errorMessage: "Pairing code used."
                    )
                case "ok":
                    return ScriptedMacTransport.pairExchangeSuccess(
                        url: request.url,
                        token: "poki_0000000000000010.fixture-manual-token",
                        tokenId: "0000000000000010",
                        label: "iPhone",
                        macName: "Mac Studio"
                    )
                default:
                    throw URLError(.cannotConnectToHost)
                }
            }
            return ScriptedMacTransport.mcpProbeResponse(for: request, toolNames: ["list_mac_files", "fetch_mac_file"])
        }

        let voice = TestAppFactory.makeVoice(transport: transport, storage: storage)

        let existingA = try XCTUnwrap(MacForwardConfig(urlString: "http://192.168.1.50:47210", token: "poki_0000000000000009.fixture-mac-a", label: "Mac A"))
        try MacForwardStore.save(existingA, in: storage)

        let manual = MacPairingManualModel()
        manual.serverAddress = "http://192.168.1.88:47210"
        manual.pairingCode = "k7p9m2x4n8q3"

        let expiredResult = await manual.submit(using: voice)
        XCTAssertNil(expiredResult)
        XCTAssertEqual(manual.failure, .codeExpired)
        XCTAssertEqual(manual.serverAddress, "http://192.168.1.88:47210", "Address must be preserved after expired code")
        XCTAssertEqual(manual.pairingCode, "k7p9m2x4n8q3", "Code must be preserved after failure")
        XCTAssertEqual(lock.withLock { lastSubmittedCode }, "K7P9-M2X4-N8Q3")
        XCTAssertEqual(MacForwardStore.load(in: storage), existingA, "Failed re-pair must preserve existing Mac A")

        lock.withLock { behavior = "used" }
        let usedResult = await manual.submit(using: voice)
        XCTAssertNil(usedResult)
        XCTAssertEqual(manual.failure, .codeAlreadyUsed)
        XCTAssertEqual(MacForwardStore.load(in: storage), existingA)

        lock.withLock { behavior = "ok" }
        manual.pairingCode = "M4N5P6Q7R8S9"
        let paired = await manual.submit(using: voice)
        XCTAssertEqual(paired?.displayName, "Mac Studio")
        XCTAssertEqual(paired?.endpoint.mcpURL.absoluteString, "http://192.168.1.88:47210/mcp")
        XCTAssertEqual(MacForwardStore.load(in: storage), paired)
        if case .finished(let probe) = voice.macForward.probeState {
            XCTAssertEqual(probe.outcome, .connected(toolCount: 2))
        } else {
            XCTFail("Expected finished probe state after manual pair, got \(voice.macForward.probeState)")
        }
    }

    func testDiscoveryLifecycleStartsStopsDetectsLocalNetworkDenialAndAllowsManualFallbackWhenEmpty() async throws {
        var createdBrowsers: [FakeBonjourBrowser] = []
        let discovery = MacForwardDiscovery {
            let browser = FakeBonjourBrowser()
            createdBrowsers.append(browser)
            return browser
        }

        let session1 = discovery.beginSession()
        XCTAssertTrue(discovery.isRunning)
        XCTAssertEqual(discovery.state, .searching)
        XCTAssertEqual(createdBrowsers.count, 1)
        XCTAssertEqual(createdBrowsers[0].startCount, 1)

        let endpoint = try XCTUnwrap(MacForwardEndpoint(string: "http://mac-studio-home.local:47210"))
        let foundMac = MacForwardDiscoveredMac(
            id: "studio",
            serviceName: "Poki-CLI-Mac-Studio",
            displayName: MacForwardDiscoveredMac.friendlyName(from: "Poki-CLI-Mac-Studio"),
            endpoint: endpoint
        )
        XCTAssertEqual(foundMac.displayName, "Mac Studio")
        createdBrowsers[0].emit(.updated([foundMac]))
        XCTAssertEqual(discovery.macs, [foundMac])

        let manual = MacPairingManualModel()
        manual.selectNearbyMac(foundMac)
        XCTAssertEqual(manual.serverAddress, "http://mac-studio-home.local:47210")
        XCTAssertEqual(manual.selectedMacName, "Mac Studio")

        XCTAssertTrue(LiveMacForwardBonjourBrowser.isLocalNetworkPermissionError(.dns(DNSServiceErrorType(-65570))))
        XCTAssertTrue(LiveMacForwardBonjourBrowser.isLocalNetworkPermissionError(.posix(.EPERM)))
        XCTAssertFalse(LiveMacForwardBonjourBrowser.isLocalNetworkPermissionError(.posix(.ECONNREFUSED)))

        manual.pairingCode = "ABCD-EFGH-JKLM"
        createdBrowsers[0].emit(.permissionDenied)
        XCTAssertEqual(discovery.state, .permissionDenied)
        XCTAssertTrue(discovery.macs.isEmpty)
        XCTAssertEqual(manual.serverAddress, "http://mac-studio-home.local:47210", "Permission denial must preserve entered address")
        XCTAssertEqual(manual.pairingCode, "ABCD-EFGH-JKLM", "Permission denial must preserve entered code")

        discovery.retryIfPermissionDenied()
        XCTAssertEqual(createdBrowsers.count, 2)
        XCTAssertEqual(createdBrowsers[0].stopCount, 1)
        XCTAssertEqual(discovery.state, .searching)

        let deniedTransport = ScriptedMacTransport { _ in
            let underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
            throw NSError(domain: NSURLErrorDomain, code: URLError.cannotConnectToHost.rawValue, userInfo: [
                NSUnderlyingErrorKey: underlying,
            ])
        }
        let voice = TestAppFactory.makeVoice(transport: deniedTransport, storage: isolated.storage)

        let deniedOutcome = await manual.submit(using: voice)
        XCTAssertNil(deniedOutcome)
        XCTAssertTrue(manual.isLocalNetworkDenied)
        XCTAssertEqual(manual.serverAddress, "http://mac-studio-home.local:47210")
        XCTAssertEqual(manual.pairingCode, "ABCD-EFGH-JKLM")

        // Local network permission allowed, Bonjour discovered 0 services, manual reachable address still succeeds.
        XCTAssertTrue(discovery.macs.isEmpty)
        let okTransport = ScriptedMacTransport { request in
            if request.url.path() == "/pair/exchange" {
                return ScriptedMacTransport.pairExchangeSuccess(
                    url: request.url,
                    token: "poki_0000000000000011.fixture-no-bonjour-token",
                    macName: "Direct LAN Mac"
                )
            }
            return ScriptedMacTransport.mcpProbeResponse(for: request, toolNames: ["list_mac_files"])
        }
        voice.macForward = MacForwardRuntime(client: MacForwardClient(transport: okTransport))
        let directPaired = await manual.submit(using: voice)
        XCTAssertEqual(directPaired?.displayName, "Direct LAN Mac")

        discovery.endSession(session1)
        XCTAssertFalse(discovery.isRunning)
        XCTAssertEqual(discovery.state, .idle)
        XCTAssertEqual(createdBrowsers[1].stopCount, 1, "Leaving page must stop Bonjour browsing immediately")
    }

    func testOnDemandProbeUpdatesSettingsStatusWithoutMutatingActiveVoiceSessionTools() async throws {
        let storage = isolated.storage
        let config = try XCTUnwrap(MacForwardConfig(urlString: "http://192.168.1.42:47210", token: "poki_0000000000000012.fixture-probe-token", label: "Mac Studio"))
        try MacForwardStore.save(config, in: storage)

        let lock = NSLock()
        var mode = "connected"
        let transport = ScriptedMacTransport { request in
            switch lock.withLock({ mode }) {
            case "connected":
                return ScriptedMacTransport.mcpProbeResponse(
                    for: request,
                    toolNames: ["list_mac_files", "fetch_mac_file", "transfer_latest_quote"]
                )
            case "unauthorized":
                return ScriptedMacTransport.mcpUnauthorizedResponse(url: request.url)
            default:
                throw URLError(.cannotConnectToHost)
            }
        }

        let voice = TestAppFactory.makeVoice(transport: transport, storage: storage)

        let activeTool = MacForwardTool(
            remoteName: "existing_live_tool",
            exposedName: "existing_live_tool",
            description: "Active voice session tool",
            inputSchemaJSON: Data("{\"type\":\"object\",\"properties\":{}}".utf8)
        )
        let activeSnapshot = MacForwardSessionSnapshot.ready(endpoint: config.endpoint, tools: [activeTool])
        voice.macForward.activateSession(activeSnapshot)

        let fixedDate = Date(timeIntervalSince1970: 1_790_000_000)
        let okProbe = await voice.probeMacForwardConnection { fixedDate }
        XCTAssertEqual(okProbe?.outcome, .connected(toolCount: 3))
        XCTAssertEqual(voice.macForward.sessionSnapshot, activeSnapshot, "Settings probe must never overwrite active voice session snapshot")
        XCTAssertTrue(voice.macForward.handlesTool("existing_live_tool"))
        XCTAssertFalse(voice.macForward.handlesTool("transfer_latest_quote"))

        lock.withLock { mode = "unauthorized" }
        let authProbe = await voice.probeMacForwardConnection { fixedDate }
        XCTAssertEqual(authProbe?.outcome, .failed(.unauthorized(host: "192.168.1.42:47210")))
        XCTAssertEqual(voice.macForward.sessionSnapshot, activeSnapshot, "Failed probe must never clear active voice session tools")

        // Discovery 401 banner must stay distinct from exchange expired-code 401 copy.
        AppLocalization.shared.preference = "vi"
        let expiredCodeCopy = MacForwardPairingCopy.failureReason(.codeExpired)
        let revokedTokenCopy = MacForwardProbeCopy.unauthorizedBanner()
        XCTAssertNotEqual(expiredCodeCopy, revokedTokenCopy)
        XCTAssertTrue(expiredCodeCopy.contains("Mã ghép nối"))
        XCTAssertTrue(revokedTokenCopy.contains("thông tin xác thực truy cập"))

        lock.withLock { mode = "unreachable" }
        let offlineProbe = await voice.probeMacForwardConnection { fixedDate }
        if case .failed(.unreachable(let host, _)) = offlineProbe?.outcome {
            XCTAssertEqual(host, "192.168.1.42:47210")
        } else {
            XCTFail("Expected unreachable probe failure, got \(String(describing: offlineProbe))")
        }
        XCTAssertEqual(voice.macForward.sessionSnapshot, activeSnapshot)
    }

    func testOrphanedKeychainTokenTreatedAsUnpairedAndDeepLinkSwitchesMacAToBAndUnpairClearsAll() async throws {
        let storage = isolated.storage
        let orphanToken = "poki_0000000000000013.fixture-orphan-token"
        try Keychain.write(Data(orphanToken.utf8), account: "macForward.bearerToken", storage: storage)

        XCTAssertNil(MacForwardStore.load(in: storage), "Orphaned Keychain token without endpoint must be treated as unpaired")
        XCTAssertEqual(MacSettingsHomeRowState.resolve(config: MacForwardStore.load(in: storage), probeState: .idle), .unpaired)

        let transport = ScriptedMacTransport { request in
            let code = request.json?["code"] as? String ?? ""
            if code == "EXPIRED-CODE" {
                return ScriptedMacTransport.pairExchangeFailure(url: request.url, errorCode: "expired_code")
            }
            if request.url.host() == "192.168.1.20" {
                return ScriptedMacTransport.pairExchangeSuccess(
                    url: request.url, token: "poki_0000000000000014.fixture-token-a", macName: "Mac A"
                )
            }
            return ScriptedMacTransport.pairExchangeSuccess(
                url: request.url, token: "poki_0000000000000015.fixture-token-b", macName: "Mac B"
            )
        }

        let voice = TestAppFactory.makeVoice(transport: transport, storage: storage)

        let linkA = try XCTUnwrap(URL(string: "poki://pair-mac?url=http%3A%2F%2F192.168.1.20%3A47210&code=AAAA-BBBB-CCCC&name=Mac%20A"))
        let statusA = await voice.handleMacPairingLink(linkA, autoDismissAfter: nil)?.value
        XCTAssertEqual(statusA, .connected(macName: "Mac A"))
        XCTAssertEqual(voice.observedMacForwardConfig?.displayName, "Mac A")
        XCTAssertEqual(voice.observedMacForwardConfig?.token, "poki_0000000000000014.fixture-token-a")

        // Invalid deep link for Mac B preserves Mac A.
        let badLinkB = try XCTUnwrap(URL(string: "poki://pair-mac?url=http%3A%2F%2F192.168.1.21%3A47210&code=EXPIRED-CODE&name=Mac%20B"))
        let badStatusB = await voice.handleMacPairingLink(badLinkB, autoDismissAfter: nil)?.value
        XCTAssertEqual(badStatusB, .failed(.codeExpired))
        XCTAssertEqual(MacForwardStore.load(in: storage)?.displayName, "Mac A")

        // Valid deep link for Mac B replaces Mac A and persists across a fresh VoiceModel (relaunch simulation).
        let linkB = try XCTUnwrap(URL(string: "poki://pair-mac?url=http%3A%2F%2F192.168.1.21%3A47210&code=DDDD-EEEE-FFFF&name=Mac%20B"))
        let statusB = await voice.handleMacPairingLink(linkB, autoDismissAfter: nil)?.value
        XCTAssertEqual(statusB, .connected(macName: "Mac B"))

        let relaunchedVoice = TestAppFactory.makeVoice(storage: storage)
        XCTAssertEqual(relaunchedVoice.observedMacForwardConfig?.displayName, "Mac B")
        XCTAssertEqual(relaunchedVoice.observedMacForwardConfig?.endpoint.displayHost, "192.168.1.21:47210")

        // Unpair removes both saved endpoint and Keychain token and returns to unpaired.
        voice.clearMacForward()
        XCTAssertNil(MacForwardStore.load(in: storage))
        XCTAssertNil(try? Keychain.read("macForward.bearerToken", storage: storage))
        XCTAssertEqual(voice.macForward.probeState, .idle)
    }

    func testSettingsHomeShowsMacRowInHowPokiWorksAndSyncsWithDeepLinkAndProbeStates() async throws {
        let storage = isolated.storage
        let app = TestAppFactory.makeApp(storage: storage)
        let chat = ChatModel(app: app)
        defer { app.stopSession() }

        let lock = NSLock()
        var probeMode = "ok"
        let transport = ScriptedMacTransport { request in
            if request.url.path() == "/pair/exchange" {
                return ScriptedMacTransport.pairExchangeSuccess(
                    url: request.url,
                    token: "poki_0000000000000016.fixture-home-token",
                    macName: "mac-studio-home.local:47210"
                )
            }
            switch lock.withLock({ probeMode }) {
            case "unauthorized":
                return ScriptedMacTransport.mcpUnauthorizedResponse(url: request.url)
            case "offline":
                throw URLError(.cannotConnectToHost)
            default:
                return ScriptedMacTransport.mcpProbeResponse(for: request, toolNames: ["list_mac_files"])
            }
        }
        app.voice.macForward = MacForwardRuntime(client: MacForwardClient(transport: transport))

        AppLocalization.shared.preference = "vi"
        let rendered = try host.show(
            PokiDetailsView(openSetup: {}, path: .constant(NavigationPath()))
                .environment(app)
                .environment(chat)
                .environment(\.locale, AppLocalization.locale)
        )
        TestWindowHost.settle {
            TestAccessibility.element(identifier: "details.mac", in: rendered) != nil
                && TestAccessibility.element(identifier: "details.hands", in: rendered) != nil
        }

        let setupRow = try XCTUnwrap(TestAccessibility.element(identifier: "details.hands", in: rendered))
        let macRowUnpaired = try XCTUnwrap(TestAccessibility.element(identifier: "details.mac", in: rendered))
        let unpairedTexts = TestAccessibility.visibleTexts(in: macRowUnpaired)
        XCTAssertTrue(unpairedTexts.contains { $0.contains("Mac") }, "Got: \(unpairedTexts)")
        XCTAssertTrue(unpairedTexts.contains { $0.contains("Chưa ghép nối") }, "Got: \(unpairedTexts)")

        // External deep link updates the live Settings Home row immediately without pushing/remounting.
        let link = try XCTUnwrap(URL(string: "poki://pair-mac?url=http%3A%2F%2F192.168.1.42%3A47210&code=K7P9-M2X4-N8Q3"))
        _ = await app.voice.handleMacPairingLink(link, autoDismissAfter: nil)?.value
        TestWindowHost.settle {
            guard let row = TestAccessibility.element(identifier: "details.mac", in: rendered) else { return false }
            return TestAccessibility.visibleTexts(in: row).contains { $0.contains("mac-studio-home.local:47210") }
        }
        let macRowPaired = try XCTUnwrap(TestAccessibility.element(identifier: "details.mac", in: rendered))
        XCTAssertLessThanOrEqual(
            macRowPaired.accessibilityFrame.height,
            setupRow.accessibilityFrame.height + 2,
            "Long Mac host name on Settings Home row must stay single-line"
        )

        lock.withLock { probeMode = "offline" }
        _ = await app.voice.probeMacForwardConnection()
        TestWindowHost.settle {
            guard let row = TestAccessibility.element(identifier: "details.mac", in: rendered) else { return false }
            return TestAccessibility.visibleTexts(in: row).contains { $0.contains("Không thể kết nối") }
        }
        let macRowOffline = try XCTUnwrap(TestAccessibility.element(identifier: "details.mac", in: rendered))
        XCTAssertTrue(TestAccessibility.visibleTexts(in: macRowOffline).contains { $0.contains("Không thể kết nối") })

        lock.withLock { probeMode = "unauthorized" }
        _ = await app.voice.probeMacForwardConnection()
        TestWindowHost.settle {
            guard let row = TestAccessibility.element(identifier: "details.mac", in: rendered) else { return false }
            return TestAccessibility.visibleTexts(in: row).contains { $0.contains("Thông tin đăng nhập đã hết hạn") }
        }
        let macRowExpired = try XCTUnwrap(TestAccessibility.element(identifier: "details.mac", in: rendered))
        XCTAssertTrue(TestAccessibility.visibleTexts(in: macRowExpired).contains { $0.contains("Thông tin đăng nhập đã hết hạn") })
    }

    func testMacSettingsCopyFollowsBothLanguages() {
        let cases: [(
            language: String,
            notPaired: String,
            offline: String,
            expired: String,
            toolsReady: String,
            unauthorizedBanner: String,
            localNetworkDenied: String
        )] = [
            (
                "en",
                "Not Paired",
                "Unable to Connect",
                "Credentials Expired",
                "6 ready",
                "Mac rejected the access credentials (token revoked or expired). Scan a QR code to pair again.",
                "Local Network access is off for Poki. Turn on Local Network in Settings to find and connect to your Mac."
            ),
            (
                "vi",
                "Chưa ghép nối",
                "Không thể kết nối",
                "Thông tin đăng nhập đã hết hạn",
                "6 sẵn sàng",
                "Mac đã từ chối thông tin xác thực truy cập (token đã bị thu hồi hoặc hết hạn). Quét mã QR để ghép nối lại.",
                "Quyền truy cập Mạng cục bộ của Poki đang tắt. Bật Mạng cục bộ trong Cài đặt để tìm và kết nối với Mac."
            ),
        ]

        for expected in cases {
            AppLocalization.shared.preference = expected.language
            XCTAssertEqual(MacSettingsHomeRowState.unpaired.value, expected.notPaired, expected.language)
            XCTAssertEqual(MacSettingsHomeRowState.offline.value, expected.offline, expected.language)
            XCTAssertEqual(MacSettingsHomeRowState.credentialsExpired.value, expected.expired, expected.language)
            XCTAssertEqual(MacForwardProbeCopy.toolsReadyText(6), expected.toolsReady, expected.language)
            XCTAssertEqual(MacForwardProbeCopy.unauthorizedBanner(), expected.unauthorizedBanner, expected.language)
            XCTAssertEqual(
                MacForwardProbeCopy.offlineBanner(for: .localNetworkDenied(host: "mac.local:47210")),
                expected.localNetworkDenied,
                expected.language
            )
        }
    }

    func testAllMacSettingsSymbolsResolveOnIOS() {
        for symbol in MacSettingsSymbols.all {
            XCTAssertNotNil(
                UIImage(systemName: symbol),
                "SF Symbol \(symbol) must exist on iOS"
            )
        }
    }

    func testScanRePairFailureOnOfflineAndUnauthorizedPagesShowsScanErrorAllowsRescanAndPreservesOriginalMac() async throws {
        let storage = isolated.storage
        let app = TestAppFactory.makeApp(storage: storage)
        let chat = ChatModel(app: app)
        defer { app.stopSession() }

        let lock = NSLock()
        var probeMode = "offline"
        var exchangeMode = "expired_code"

        let transport = ScriptedMacTransport { request in
            if request.url.path() == "/pair/exchange" {
                switch lock.withLock({ exchangeMode }) {
                case "expired_code":
                    return ScriptedMacTransport.pairExchangeFailure(
                        url: request.url, errorCode: "expired_code", errorMessage: "Pairing code expired."
                    )
                case "code_already_used":
                    return ScriptedMacTransport.pairExchangeFailure(
                        url: request.url, errorCode: "code_already_used", errorMessage: "Pairing code already used."
                    )
                default:
                    return ScriptedMacTransport.pairExchangeSuccess(
                        url: request.url, token: "poki_0000000000000021.fixture-mac-b-token", macName: "Mac B"
                    )
                }
            }
            if request.url.host() == "192.168.1.99" {
                return ScriptedMacTransport.mcpProbeResponse(for: request, toolNames: ["list_mac_files"])
            }
            switch lock.withLock({ probeMode }) {
            case "unauthorized":
                return ScriptedMacTransport.mcpUnauthorizedResponse(url: request.url)
            default:
                throw URLError(.cannotConnectToHost)
            }
        }
        app.voice.macForward = MacForwardRuntime(client: MacForwardClient(transport: transport))

        let originalMacA = try app.voice.configureMacForward(
            endpoint: "http://192.168.1.40:47210",
            token: "poki_0000000000000020.fixture-mac-a-token",
            label: "Mac A"
        )
        let scannedQRString = "poki://pair-mac?url=http%3A%2F%2F192.168.1.99%3A47210&code=K7P9-M2X4-N8Q3&name=Mac%20B"
        let acceptedScanURL = try XCTUnwrap(
            PairingScanner.acceptedURL(from: scannedQRString, accepts: MacForwardPairingLink.isValidPairingURL)
        )

        AppLocalization.shared.preference = "vi"

        // Case 1: State 4a (Unable to Connect / Offline) -> tap Scan QR -> expired code & used code
        _ = await app.voice.probeMacForwardConnection()
        let offlineScanState = MacPairingScanState()
        let offlineWindow = try host.show(
            NavigationStack { MacPairingSettingsView(scanState: offlineScanState).settingsPage() }
                .environment(app)
                .environment(chat)
                .environment(\.locale, AppLocalization.locale)
        )
        TestWindowHost.settle {
            TestAccessibility.element(identifier: "mac.settings.offlineBanner", in: offlineWindow) != nil
                && TestAccessibility.element(identifier: "mac.settings.scan", in: offlineWindow) != nil
        }
        let offlineScanButton = try XCTUnwrap(TestAccessibility.element(identifier: "mac.settings.scan", in: offlineWindow))
        XCTAssertTrue(offlineScanButton.accessibilityActivate(), "Scan button on Offline page must activate")
        TestWindowHost.settle { offlineScanState.isScannerPresented }
        XCTAssertTrue(offlineScanState.isScannerPresented, "Tapping Scan QR on Offline page must open scanner sheet")

        offlineScanState.isScannerPresented = false
        await offlineScanState.handleScannedURL(acceptedScanURL, using: app.voice)
        TestWindowHost.settle { TestAccessibility.element(identifier: "mac.settings.scanError", in: offlineWindow) != nil }

        let offlineExpiredBanner = try XCTUnwrap(
            TestAccessibility.element(identifier: "mac.settings.scanError", in: offlineWindow),
            "Offline page must display scan error banner when scanned code is expired"
        )
        let offlineExpiredTexts = TestAccessibility.visibleTexts(in: offlineExpiredBanner)
        XCTAssertTrue(offlineExpiredTexts.contains { $0.contains("Mã ghép nối này đã hết hạn") }, "Got: \(offlineExpiredTexts)")
        captureWindow(offlineWindow, named: "r102_offline_scan_expired")
        XCTAssertEqual(MacForwardStore.load(in: storage), originalMacA, "Failed scan on Offline page must preserve Mac A")
        XCTAssertEqual(
            try Keychain.read("macForward.bearerToken", storage: storage),
            Data(originalMacA.token.utf8),
            "Failed scan on Offline page must preserve Mac A Keychain token"
        )
        XCTAssertFalse(offlineScanState.isPairingFromScan)

        let offlineRescanButton = try XCTUnwrap(TestAccessibility.element(identifier: "mac.settings.scan", in: offlineWindow))
        XCTAssertTrue(offlineRescanButton.accessibilityActivate(), "User must be able to re-scan from Offline page")
        TestWindowHost.settle { offlineScanState.isScannerPresented }
        XCTAssertTrue(offlineScanState.isScannerPresented)
        XCTAssertNil(offlineScanState.scanError, "Starting a re-scan must clear prior scan error")

        lock.withLock { exchangeMode = "code_already_used" }
        offlineScanState.isScannerPresented = false
        await offlineScanState.handleScannedURL(acceptedScanURL, using: app.voice)
        TestWindowHost.settle {
            guard let banner = TestAccessibility.element(identifier: "mac.settings.scanError", in: offlineWindow) else { return false }
            return TestAccessibility.visibleTexts(in: banner).contains { $0.contains("Mã ghép nối này đã được sử dụng") }
        }
        let offlineUsedBanner = try XCTUnwrap(TestAccessibility.element(identifier: "mac.settings.scanError", in: offlineWindow))
        XCTAssertTrue(TestAccessibility.visibleTexts(in: offlineUsedBanner).contains { $0.contains("Mã ghép nối này đã được sử dụng") })
        XCTAssertEqual(MacForwardStore.load(in: storage), originalMacA)

        // Case 2: State 4b (Credentials Expired / HTTP 401) -> tap Scan QR -> used code & expired code, then valid Mac B
        lock.withLock { probeMode = "unauthorized" }
        _ = await app.voice.probeMacForwardConnection()
        let unauthScanState = MacPairingScanState()
        let unauthWindow = try host.show(
            NavigationStack { MacPairingSettingsView(scanState: unauthScanState).settingsPage() }
                .environment(app)
                .environment(chat)
                .environment(\.locale, AppLocalization.locale)
        )
        TestWindowHost.settle {
            TestAccessibility.element(identifier: "mac.settings.unauthorizedBanner", in: unauthWindow) != nil
                && TestAccessibility.element(identifier: "mac.settings.scan", in: unauthWindow) != nil
        }
        let unauthScanButton = try XCTUnwrap(TestAccessibility.element(identifier: "mac.settings.scan", in: unauthWindow))
        XCTAssertTrue(unauthScanButton.accessibilityActivate(), "Scan button on Credentials Expired page must activate")
        TestWindowHost.settle { unauthScanState.isScannerPresented }
        XCTAssertTrue(unauthScanState.isScannerPresented, "Tapping Scan QR on Credentials Expired page must open scanner sheet")

        unauthScanState.isScannerPresented = false
        await unauthScanState.handleScannedURL(acceptedScanURL, using: app.voice)
        TestWindowHost.settle { TestAccessibility.element(identifier: "mac.settings.scanError", in: unauthWindow) != nil }

        let unauthUsedBanner = try XCTUnwrap(
            TestAccessibility.element(identifier: "mac.settings.scanError", in: unauthWindow),
            "Credentials Expired page must display scan error banner distinct from revoked-token banner"
        )
        let unauthUsedTexts = TestAccessibility.visibleTexts(in: unauthUsedBanner)
        XCTAssertTrue(unauthUsedTexts.contains { $0.contains("Mã ghép nối này đã được sử dụng") }, "Got: \(unauthUsedTexts)")
        let revokedBanner = try XCTUnwrap(TestAccessibility.element(identifier: "mac.settings.unauthorizedBanner", in: unauthWindow))
        XCTAssertTrue(TestAccessibility.visibleTexts(in: revokedBanner).contains { $0.contains("thông tin xác thực truy cập") })
        captureWindow(unauthWindow, named: "r102_unauth_scan_used")
        XCTAssertEqual(MacForwardStore.load(in: storage), originalMacA)
        XCTAssertEqual(try Keychain.read("macForward.bearerToken", storage: storage), Data(originalMacA.token.utf8))
        XCTAssertFalse(unauthScanState.isPairingFromScan)

        let unauthRescanButton = try XCTUnwrap(TestAccessibility.element(identifier: "mac.settings.scan", in: unauthWindow))
        XCTAssertTrue(unauthRescanButton.accessibilityActivate(), "User must be able to re-scan from Credentials Expired page")
        TestWindowHost.settle { unauthScanState.isScannerPresented }
        XCTAssertTrue(unauthScanState.isScannerPresented)
        XCTAssertNil(unauthScanState.scanError)

        lock.withLock { exchangeMode = "expired_code" }
        unauthScanState.isScannerPresented = false
        await unauthScanState.handleScannedURL(acceptedScanURL, using: app.voice)
        TestWindowHost.settle {
            guard let banner = TestAccessibility.element(identifier: "mac.settings.scanError", in: unauthWindow) else { return false }
            return TestAccessibility.visibleTexts(in: banner).contains { $0.contains("Mã ghép nối này đã hết hạn") }
        }
        let unauthExpiredBanner = try XCTUnwrap(TestAccessibility.element(identifier: "mac.settings.scanError", in: unauthWindow))
        XCTAssertTrue(TestAccessibility.visibleTexts(in: unauthExpiredBanner).contains { $0.contains("Mã ghép nối này đã hết hạn") })
        XCTAssertEqual(MacForwardStore.load(in: storage), originalMacA)

        // Follow-up valid re-scan succeeds, clears error, and switches to Mac B.
        lock.withLock { exchangeMode = "ok" }
        await unauthScanState.handleScannedURL(acceptedScanURL, using: app.voice)
        TestWindowHost.settle { TestAccessibility.element(identifier: "mac.settings.toolsCount", in: unauthWindow) != nil }
        XCTAssertNil(unauthScanState.scanError)
        XCTAssertEqual(MacForwardStore.load(in: storage)?.displayName, "Mac B")
        XCTAssertEqual(MacForwardStore.load(in: storage)?.token, "poki_0000000000000021.fixture-mac-b-token")
    }

    func testExternalMacPairingLinkThroughAppEntryKeepsSettingsHomeAndMacDetailOpen() async throws {
        let priorLiveConfig = MacForwardStore.load(in: .live)
        MacForwardStore.clear(in: .live)
        let server = try LocalLoopbackMacServer()
        let port = try server.start()
        defer {
            server.stop()
            if let priorLiveConfig {
                try? MacForwardStore.save(priorLiveConfig, in: .live)
            } else {
                MacForwardStore.clear(in: .live)
            }
        }

        let shotsDir = ProcessInfo.processInfo.environment["POKI_MAC_SHOTS_DIR"]
        if let shotsDir {
            try FileManager.default.createDirectory(atPath: shotsDir, withIntermediateDirectories: true)
        }

        // Vision misreads Vietnamese accents, and this test is about navigation, so it runs in English.
        AppLocalization.shared.preference = "en"
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hostWindow = try XCTUnwrap(scene.windows.first { $0.rootViewController != nil && $0 !== self.host.window })
        hostWindow.makeKeyAndVisible()
        let rootVC = try XCTUnwrap(hostWindow.rootViewController)

        func openExternalURL(_ urlString: String) async throws {
            let url = try XCTUnwrap(URL(string: urlString))
            let opened = await UIApplication.shared.open(url)
            XCTAssertTrue(opened, "Formal external URL open must succeed for \(urlString)")
        }

        func renderHostImage() -> UIImage {
            TestWindowHost.renderImage(of: hostWindow)
        }

        func captureHost(_ name: String) -> UIImage {
            let image = renderHostImage()
            if let shotsDir, let png = image.pngData() {
                try? png.write(to: URL(fileURLWithPath: shotsDir).appendingPathComponent("\(name).png"))
            }
            return image
        }

        // Open Settings via Poki's formal URL entry, then return to Settings Home.
        try await openExternalURL("poki://approvals")
        await TestWindowHost.settleAsync(for: 4) {
            rootVC.presentedViewController?.viewIfLoaded?.window != nil
                && rootVC.presentedViewController?.isBeingPresented == false
        }
        let settingsVC = try XCTUnwrap(rootVC.presentedViewController, "Settings fullScreenCover must be presented")
        if let nav = findNavigationController(in: settingsVC) {
            nav.popToRootViewController(animated: false)
        }
        await TestWindowHost.settleAsync(for: 3) {
            self.recognizedStrings(in: renderHostImage()).contains { $0.text == "Mac" }
        }
        let initialTexts = recognizedStrings(in: renderHostImage())
        XCTAssertTrue(initialTexts.contains { $0.text == "Mac" }, "Settings Home must visibly show Mac row; saw: \(initialTexts.map(\.text))")

        let encodedBase = try XCTUnwrap("http://127.0.0.1:\(port)".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
        let urlA = "poki://pair-mac?url=\(encodedBase)&code=MACA-1111-1111&name=Mac%20A"
        let urlB = "poki://pair-mac?url=\(encodedBase)&code=MACB-2222-2222&name=Mac%20B"
        let urlExpired = "poki://pair-mac?url=\(encodedBase)&code=EXPD-9999-9999&name=Mac%20Bad"

        // 1. Settings Home: pair Mac A via formal external link -> must STAY on Settings Home and show Mac A.
        try await openExternalURL(urlA)
        await TestWindowHost.settleAsync(for: 4) {
            MacForwardStore.load(in: .live)?.displayName == "Mac A"
                && self.recognizedStrings(in: renderHostImage()).contains { $0.text.contains("Mac A") }
        }
        XCTAssertTrue(
            rootVC.presentedViewController === settingsVC,
            "Opening poki://pair-mac on Settings Home must keep Settings Home open instead of dismissing to Chat"
        )
        let homeAImage = captureHost("r101_home_paired_mac_a")
        let homeATexts = recognizedStrings(in: homeAImage).map(\.text)
        XCTAssertTrue(homeATexts.contains { $0.contains("How Poki Works") }, "Must remain on Settings Home; saw: \(homeATexts)")
        XCTAssertTrue(homeATexts.contains { $0.contains("Mac A") }, "Settings Home must visibly update to Mac A; saw: \(homeATexts)")

        // 2. Settings Home: switch Mac A -> Mac B via formal external link -> stays on Settings Home and updates to Mac B.
        try await openExternalURL(urlB)
        await TestWindowHost.settleAsync(for: 4) {
            MacForwardStore.load(in: .live)?.displayName == "Mac B"
                && self.recognizedStrings(in: renderHostImage()).contains { $0.text.contains("Mac B") }
        }
        XCTAssertTrue(rootVC.presentedViewController === settingsVC, "Switching Mac A -> B must keep Settings Home open")
        let homeBImage = captureHost("r101_home_switched_mac_b")
        let homeBTexts = recognizedStrings(in: homeBImage).map(\.text)
        XCTAssertTrue(homeBTexts.contains { $0.contains("Mac B") }, "Settings Home must visibly update to Mac B; saw: \(homeBTexts)")
        XCTAssertEqual(MacForwardStore.load(in: .live)?.displayName, "Mac B")

        // 3. Settings Home: invalid/expired external link -> stays on Settings Home, shows failure banner, preserves Mac B.
        try await openExternalURL(urlExpired)
        await TestWindowHost.settleAsync(for: 4) {
            self.recognizedStrings(in: renderHostImage()).contains { $0.text.contains("expired") }
        }
        XCTAssertTrue(rootVC.presentedViewController === settingsVC, "Invalid pairing link must keep Settings Home open")
        let homeExpiredImage = captureHost("r101_home_expired_preserves_b")
        let homeExpiredTexts = recognizedStrings(in: homeExpiredImage).map(\.text)
        XCTAssertTrue(homeExpiredTexts.contains { $0.contains("expired") }, "Settings Home must visibly show expired-code banner; saw: \(homeExpiredTexts)")
        XCTAssertTrue(
            homeExpiredTexts.contains { $0.range(of: "(Mac|Мас) ?B", options: .regularExpression) != nil },
            // Vision sometimes reads "Mac" in Cyrillic letters.
            "Settings Home must preserve Mac B; saw: \(homeExpiredTexts)"
        )
        XCTAssertEqual(MacForwardStore.load(in: .live)?.displayName, "Mac B")

        // 4. Open Mac Detail Page from Settings Home -> verify Mac B (3 tools) is visible.
        let macObservation = try XCTUnwrap(
            recognizedStrings(in: renderHostImage()).first { $0.text == "Mac" },
            "Must locate visible Mac row on Settings Home"
        )
        let collectionView = try XCTUnwrap(findCollectionView(in: settingsVC.view), "Settings Home List must host a UICollectionView")
        let tapPointInWindow = CGPoint(
            x: macObservation.boundingBox.midX * hostWindow.bounds.width,
            y: (1 - macObservation.boundingBox.midY) * hostWindow.bounds.height
        )
        let tapPointInList = collectionView.convert(tapPointInWindow, from: hostWindow)
        let macIndexPath = try XCTUnwrap(
            collectionView.indexPathForItem(at: tapPointInList),
            "Must resolve indexPath for visible Mac row at \(tapPointInList)"
        )
        collectionView.selectItem(at: macIndexPath, animated: false, scrollPosition: [])
        collectionView.delegate?.collectionView?(collectionView, didSelectItemAt: macIndexPath)
        await TestWindowHost.settleAsync(for: 4) {
            let texts = self.recognizedStrings(in: renderHostImage()).map(\.text)
            return texts.contains { $0.contains("Connection Management") } && texts.contains { $0.contains("3 ready") }
        }
        let detailBTexts = recognizedStrings(in: renderHostImage()).map(\.text)
        XCTAssertTrue(detailBTexts.contains { $0.contains("Connection Management") }, "Must push into Mac Detail Page; saw: \(detailBTexts)")
        XCTAssertTrue(detailBTexts.contains { $0.range(of: "(Mac|Мас) ?B", options: .regularExpression) != nil }, "Mac Detail Page must show Mac B; saw: \(detailBTexts)")

        // 5. Mac Detail Page: switch Mac B -> Mac A via formal external link -> stays on Mac Detail Page and updates to Mac A (2 tools).
        try await openExternalURL(urlA)
        await TestWindowHost.settleAsync(for: 4) {
            guard MacForwardStore.load(in: .live)?.displayName == "Mac A" else { return false }
            let texts = self.recognizedStrings(in: renderHostImage()).map(\.text)
            return texts.contains { $0.contains("Connection Management") }
                && texts.contains { $0.range(of: "(Mac|Мас) ?A", options: .regularExpression) != nil }
                && texts.contains { $0.contains("2 ready") }
        }
        XCTAssertTrue(
            rootVC.presentedViewController === settingsVC,
            "Opening poki://pair-mac on Mac Detail Page must keep Mac Detail Page open"
        )
        let detailAImage = captureHost("r101_detail_switched_mac_a")
        let detailATexts = recognizedStrings(in: detailAImage).map(\.text)
        XCTAssertTrue(detailATexts.contains { $0.contains("Connection Management") }, "Must stay on Mac Detail Page; saw: \(detailATexts)")
        XCTAssertTrue(detailATexts.contains { $0.range(of: "(Mac|Мас) ?A", options: .regularExpression) != nil }, "Mac Detail Page must update to Mac A; saw: \(detailATexts)")
        XCTAssertTrue(detailATexts.contains { $0.contains("2 ready") }, "Mac Detail Page must refresh tool count for Mac A; saw: \(detailATexts)")
        XCTAssertEqual(MacForwardStore.load(in: .live)?.displayName, "Mac A")

        // 6. Mac Detail Page: invalid/expired external link -> stays on Mac Detail Page, shows failure banner, preserves Mac A.
        try await openExternalURL(urlExpired)
        await TestWindowHost.settleAsync(for: 4) {
            self.recognizedStrings(in: renderHostImage()).contains { $0.text.contains("expired") }
        }
        XCTAssertTrue(rootVC.presentedViewController === settingsVC, "Invalid pairing link must keep Mac Detail Page open")
        let detailExpiredImage = captureHost("r101_detail_expired_preserves_a")
        let detailExpiredTexts = recognizedStrings(in: detailExpiredImage).map(\.text)
        XCTAssertTrue(detailExpiredTexts.contains { $0.contains("expired") }, "Mac Detail Page must show expired-code failure banner; saw: \(detailExpiredTexts)")
        XCTAssertTrue(
            detailExpiredTexts.contains { $0.range(of: "(Mac|Мас) ?A", options: .regularExpression) != nil },
            "Mac Detail Page must preserve Mac A; saw: \(detailExpiredTexts)"
        )
        XCTAssertEqual(MacForwardStore.load(in: .live)?.displayName, "Mac A")
        XCTAssertEqual(
            try Keychain.read("macForward.bearerToken", storage: .live),
            Data("poki_0000000000000031.fixture-r101-mac-a".utf8)
        )

        // 7. Ordinary non-pairing link (`poki://chat`) still closes Settings and returns to Chat.
        try await openExternalURL("poki://chat?text=r101-chat-check")
        await TestWindowHost.settleAsync(for: 4) { rootVC.presentedViewController == nil }
        XCTAssertNil(
            rootVC.presentedViewController,
            "Ordinary poki://chat link must retain existing behavior and dismiss Settings to Chat"
        )
        _ = captureHost("r101_after_chat_link")
    }

    private func captureWindow(_ target: UIWindow, named name: String) {
        guard let shotsDir = ProcessInfo.processInfo.environment["POKI_MAC_SHOTS_DIR"] else { return }
        try? FileManager.default.createDirectory(atPath: shotsDir, withIntermediateDirectories: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let image = TestWindowHost.renderImage(of: target)
        if let png = image.pngData() {
            try? png.write(to: URL(fileURLWithPath: shotsDir).appendingPathComponent("\(name).png"))
        }
    }

    private func recognizedStrings(in image: UIImage) -> [(text: String, boundingBox: CGRect)] {
        guard let cgImage = image.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["vi-VT", "en-US"]
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return (candidate.string, observation.boundingBox)
        }
    }

    private func findCollectionView(in view: UIView) -> UICollectionView? {
        if let cv = view as? UICollectionView { return cv }
        for subview in view.subviews {
            if let cv = findCollectionView(in: subview) { return cv }
        }
        return nil
    }

    private func findNavigationController(in controller: UIViewController) -> UINavigationController? {
        if let nav = controller as? UINavigationController { return nav }
        for child in controller.children {
            if let nav = findNavigationController(in: child) { return nav }
        }
        return nil
    }

    func testLightAndDarkModeRenderAllMacSettingsStates() async throws {
        let shotsDir = ProcessInfo.processInfo.environment["POKI_MAC_SHOTS_DIR"]
        if let shotsDir {
            try FileManager.default.createDirectory(atPath: shotsDir, withIntermediateDirectories: true)
        }

        let storage = isolated.storage
        let app = TestAppFactory.makeApp(storage: storage)
        let chat = ChatModel(app: app)
        defer { app.stopSession() }

        let lock = NSLock()
        var mode = "online"
        let transport = ScriptedMacTransport { request in
            let current = lock.withLock { mode }
            if request.url.path() == "/pair/exchange" {
                switch current {
                case "expired_code":
                    return ScriptedMacTransport.pairExchangeFailure(url: request.url, errorCode: "expired_code")
                case "used_code":
                    return ScriptedMacTransport.pairExchangeFailure(url: request.url, errorCode: "code_already_used")
                case "local_denied":
                    throw NSError(domain: NSURLErrorDomain, code: URLError.cannotConnectToHost.rawValue, userInfo: [
                        NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)),
                    ])
                default:
                    return ScriptedMacTransport.pairExchangeSuccess(
                        url: request.url, token: "poki_0000000000000017.fixture-ui-token", macName: "Mac Studio"
                    )
                }
            }
            switch current {
            case "offline":
                throw URLError(.cannotConnectToHost)
            case "unauthorized":
                return ScriptedMacTransport.mcpUnauthorizedResponse(url: request.url)
            default:
                return ScriptedMacTransport.mcpProbeResponse(for: request, toolNames: (1...6).map { "mac_tool_\($0)" })
            }
        }
        app.voice.macForward = MacForwardRuntime(client: MacForwardClient(transport: transport))

        func renderAndCapture(
            _ view: some View,
            style: UIUserInterfaceStyle,
            language: String,
            name: String,
            waitFor identifier: String
        ) throws {
            AppLocalization.shared.preference = language
            let rendered = try host.show(
                view
                    .environment(app)
                    .environment(chat)
                    .environment(\.locale, AppLocalization.locale),
                style: style
            )
            TestWindowHost.settle { TestAccessibility.element(identifier: identifier, in: rendered) != nil }
            XCTAssertNotNil(
                TestAccessibility.element(identifier: identifier, in: rendered),
                "Expected element \(identifier) in \(name)"
            )
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            if let shotsDir, let png = TestWindowHost.renderImage(of: rendered).pngData() {
                let out = URL(fileURLWithPath: shotsDir).appendingPathComponent("\(name).png")
                try png.write(to: out)
            }
        }

        func pushedDetail<V: View>(@ViewBuilder content: @escaping () -> V) -> some View {
            NavigationStack(path: .constant([1])) {
                Color.clear
                    .navigationDestination(for: Int.self) { _ in
                        content().settingsPage()
                    }
            }
        }

        // 1. Settings Home (Unpaired, Light & Dark)
        try renderAndCapture(
            PokiDetailsView(openSetup: {}, path: .constant(NavigationPath())),
            style: .light, language: "zh-Hans", name: "home_unpaired_light", waitFor: "details.mac"
        )
        try renderAndCapture(
            PokiDetailsView(openSetup: {}, path: .constant(NavigationPath())),
            style: .dark, language: "zh-Hans", name: "home_unpaired_dark", waitFor: "details.mac"
        )

        // 2. Detail State 1: Unpaired + 2 discovered Macs (Light & Dark)
        let mac1 = MacForwardDiscoveredMac(
            id: "studio",
            serviceName: "Poki-CLI-Mac-Studio",
            displayName: "Mac Studio",
            endpoint: try XCTUnwrap(MacForwardEndpoint(string: "http://mac-studio-home.local:47210"))
        )
        let mac2 = MacForwardDiscoveredMac(
            id: "mbp",
            serviceName: "Joseph的MacBook Pro",
            displayName: "Joseph的MacBook Pro",
            endpoint: try XCTUnwrap(MacForwardEndpoint(string: "http://macbook-pro.local:47210"))
        )

        func makePopulatedDiscovery() -> MacForwardDiscovery {
            let browser = FakeBonjourBrowser()
            let discovery = MacForwardDiscovery { browser }
            _ = discovery.beginSession()
            browser.emit(.updated([mac1, mac2]))
            return discovery
        }

        try renderAndCapture(
            pushedDetail { MacPairingSettingsView(discovery: makePopulatedDiscovery()) },
            style: .light, language: "zh-Hans", name: "detail_unpaired_light", waitFor: "mac.settings.scan"
        )
        try renderAndCapture(
            pushedDetail { MacPairingSettingsView(discovery: makePopulatedDiscovery()) },
            style: .dark, language: "zh-Hans", name: "detail_unpaired_dark", waitFor: "mac.settings.scan"
        )

        // 2b. Local Network Denied recovery (Light)
        let deniedBrowser = FakeBonjourBrowser()
        let deniedDiscovery = MacForwardDiscovery { deniedBrowser }
        _ = deniedDiscovery.beginSession()
        deniedBrowser.emit(.permissionDenied)
        try renderAndCapture(
            pushedDetail { MacPairingSettingsView(discovery: deniedDiscovery) },
            style: .light, language: "zh-Hans", name: "detail_localnet_denied_light", waitFor: "mac.settings.localNetworkDenied"
        )
        if let rootWindow = host.window {
            XCTAssertFalse(
                TestAccessibility.visibleTexts(in: rootWindow).contains("附近Mac"),
                "Empty Nearby Macs header must be hidden when Local Network permission is denied"
            )
        }

        // 3. Detail State 2: Manual entry with expired & used error (Light & Dark)
        lock.withLock { mode = "expired_code" }
        let manualExpired = MacPairingManualModel(preselected: mac1)
        manualExpired.pairingCode = "K7P9-M2X4-N8Q3"
        _ = await manualExpired.submit(using: app.voice)
        try renderAndCapture(
            pushedDetail { MacPairingManualView(discovery: makePopulatedDiscovery(), manual: manualExpired) },
            style: .light, language: "zh-Hans", name: "detail_manual_error_light", waitFor: "mac.manual.error"
        )

        lock.withLock { mode = "used_code" }
        let manualUsed = MacPairingManualModel(preselected: mac1)
        manualUsed.pairingCode = "K7P9-M2X4-N8Q3"
        _ = await manualUsed.submit(using: app.voice)
        try renderAndCapture(
            pushedDetail { MacPairingManualView(discovery: makePopulatedDiscovery(), manual: manualUsed) },
            style: .dark, language: "zh-Hans", name: "detail_manual_error_dark", waitFor: "mac.manual.error"
        )

        lock.withLock { mode = "local_denied" }
        let manualLocalDenied = MacPairingManualModel(preselected: mac1)
        manualLocalDenied.pairingCode = "K7P9-M2X4-N8Q3"
        _ = await manualLocalDenied.submit(using: app.voice)
        try renderAndCapture(
            pushedDetail { MacPairingManualView(discovery: deniedDiscovery, manual: manualLocalDenied) },
            style: .dark, language: "zh-Hans", name: "detail_manual_localnet_dark", waitFor: "mac.manual.localNetworkDenied"
        )

        // 4. Paired Online (Settings Home & Detail State 3, Light & Dark & English)
        lock.withLock { mode = "online" }
        _ = try app.voice.configureMacForward(endpoint: "http://mac-studio-home.local:47210", token: "poki_0000000000000017.fixture-ui-token", label: "Mac Studio")
        _ = await app.voice.probeMacForwardConnection()

        try renderAndCapture(
            PokiDetailsView(openSetup: {}, path: .constant(NavigationPath())),
            style: .light, language: "zh-Hans", name: "home_paired_light", waitFor: "details.mac"
        )
        try renderAndCapture(
            PokiDetailsView(openSetup: {}, path: .constant(NavigationPath())),
            style: .dark, language: "zh-Hans", name: "home_paired_dark", waitFor: "details.mac"
        )
        try renderAndCapture(
            PokiDetailsView(openSetup: {}, path: .constant(NavigationPath())),
            style: .light, language: "en", name: "home_paired_en_light", waitFor: "details.mac"
        )
        try renderAndCapture(
            pushedDetail { MacPairingSettingsView() },
            style: .light, language: "zh-Hans", name: "detail_paired_light", waitFor: "mac.settings.toolsCount"
        )
        try renderAndCapture(
            pushedDetail { MacPairingSettingsView() },
            style: .dark, language: "zh-Hans", name: "detail_paired_dark", waitFor: "mac.settings.toolsCount"
        )

        // 5. Offline (State 4a, Light + Home)
        lock.withLock { mode = "offline" }
        _ = await app.voice.probeMacForwardConnection()
        try renderAndCapture(
            PokiDetailsView(openSetup: {}, path: .constant(NavigationPath())),
            style: .light, language: "zh-Hans", name: "home_offline_light", waitFor: "details.mac"
        )
        try renderAndCapture(
            pushedDetail { MacPairingSettingsView() },
            style: .light, language: "zh-Hans", name: "detail_offline_light", waitFor: "mac.settings.offlineBanner"
        )

        // 6. Credentials Expired 401 (State 4b, Dark + Home)
        lock.withLock { mode = "unauthorized" }
        _ = await app.voice.probeMacForwardConnection()
        try renderAndCapture(
            PokiDetailsView(openSetup: {}, path: .constant(NavigationPath())),
            style: .dark, language: "zh-Hans", name: "home_expired_dark", waitFor: "details.mac"
        )
        try renderAndCapture(
            pushedDetail { MacPairingSettingsView() },
            style: .dark, language: "zh-Hans", name: "detail_expired_dark", waitFor: "mac.settings.unauthorizedBanner"
        )
        if let rootWindow = host.window,
           let scanButton = TestAccessibility.element(identifier: "mac.settings.scan", in: rootWindow),
           let manualButton = TestAccessibility.element(identifier: "mac.settings.manual", in: rootWindow) {
            XCTAssertEqual(
                scanButton.accessibilityFrame.width,
                manualButton.accessibilityFrame.width,
                accuracy: 2.0,
                "Manual entry button in credentials-expired state must match full primary button width without a disclosure chevron"
            )
        }
    }
}
