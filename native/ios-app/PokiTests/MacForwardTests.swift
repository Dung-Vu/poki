import Foundation
import UIKit
import XCTest
@testable import Poki

private final class MacForwardOpenAIStub: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _capturedRealtimeSession: [String: Any]?
    nonisolated(unsafe) private static var _capturedLiveSession: [String: Any]?

    static var capturedRealtimeSession: [String: Any]? { lock.withLock { _capturedRealtimeSession } }
    static var capturedLiveSession: [String: Any]? { lock.withLock { _capturedLiveSession } }

    static func reset() {
        lock.withLock {
            _capturedRealtimeSession = nil
            _capturedLiveSession = nil
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host() == "api.openai.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let data = TestURLProtocol.readBody(from: request)
        let json = TestJSON.decodeObjectIfPresent(data)
        let path = request.url?.path() ?? ""
        let body: String
        if path.hasSuffix("/realtime/client_secrets") {
            Self.lock.withLock { Self._capturedRealtimeSession = json?["session"] as? [String: Any] }
            body = #"{"value":"ek_mac_forward_test"}"#
        } else if path.hasSuffix("/live/sessions") {
            Self.lock.withLock { Self._capturedLiveSession = json?["session"] as? [String: Any] }
            body = #"{"transport":{"sdp":"sdp-live-mac-answer"}}"#
        } else {
            body = #"{}"#
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class MacForwardTests: XCTestCase {
    private var isolated: IsolatedTestStorage!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolated = try IsolatedTestStorage(prefix: "mac-forward")
    }

    override func tearDownWithError() throws {
        try isolated?.tearDown()
        isolated = nil
        try super.tearDownWithError()
    }

    func testFetchMacDocumentSavesVerifiedBytesAndReturnsAttachmentLocation() async throws {
        let name = "Trip 👨‍👩‍👧.txt"
        let result = try await fetchFixture(name: name)
        let receipt = try TestJSON.decodeObject(result.text)
        XCTAssertFalse(result.isError)
        XCTAssertEqual(receipt["saved_to"] as? String, "app_sandbox_share_ready")
        XCTAssertEqual(receipt["name"] as? String, name)
        let id = try XCTUnwrap(receipt["share_id"] as? String)
        XCTAssertNotNil(UUID(uuidString: id))
        let folder = AppFiles.support.appendingPathComponent("MacReceivedFiles").appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(name)
        XCTAssertEqual(receipt["path"] as? String, "MacReceivedFiles/\(id)/\(name)")
        XCTAssertTrue((receipt["next_step"] as? String ?? "").contains("share_received_file"))
        XCTAssertNil(receipt["contentBase64"])
        XCTAssertEqual(try Data(contentsOf: file), Data("abc".utf8))
    }

    func testFetchMacImagesImportVerifiedBytesBeforeReturningPhotosLocation() async throws {
        let library = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: library) }
        let receiver = MacForwardFileReceiver(requestPhotoAccess: { .authorized }, savePhoto: { file in
            try FileManager.default.copyItem(at: file, to: library.appendingPathComponent(file.lastPathComponent))
        })
        for ext in ["PNG", "jpg", "JPEG", "heic", "WebP", "gif"] {
            let result = try await fetchFixture(name: "picture.\(ext)", receiver: receiver)
            let receipt = try TestJSON.decodeObject(result.text)
            XCTAssertFalse(result.isError)
            XCTAssertEqual(try Data(contentsOf: library.appendingPathComponent("picture.\(ext)")), Data("abc".utf8))
            XCTAssertEqual(receipt["file_type"] as? String, "image")
            XCTAssertEqual(receipt["saved_to"] as? String, "photos_latest")
            XCTAssertEqual(receipt["name"] as? String, "picture.\(ext)")
            XCTAssertTrue((receipt["next_step"] as? String ?? "").contains("approval"))
            XCTAssertNil(receipt["contentBase64"])
        }
        let denied = MacForwardFileReceiver(requestPhotoAccess: { .denied }, savePhoto: { _ in
            XCTFail("Denied Photos access must leave the photo library untouched")
        })
        let result = try await fetchFixture(name: "picture.png", receiver: denied)
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("Settings"))
        XCTAssertFalse(result.text.contains("photos_latest"))
    }

    func testInvalidMacTransfersPreserveExistingDocumentAndReportRecovery() async throws {
        let name = "transfer-\(UUID().uuidString).txt"
        let original = try await fetchFixture(name: name)
        let first = try TestJSON.decodeObject(original.text)
        let root = AppFiles.support.appendingPathComponent("MacReceivedFiles")
        let folder = root.appendingPathComponent(try XCTUnwrap(first["share_id"] as? String))
        let file = folder.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cases: [([String: Any], String)] = [
            (["sha256": String(repeating: "0", count: 64)], "verification failed"),
            (["size": 2], "verification failed"),
            (["contentBase64": "!!!!"], "verification failed"),
            (["size": 26_214_401], "transfer limit"),
            (["fileId": "desktop/another.txt"], "does not match"),
            (["name": "../private.txt"], "does not match"),
            (["ok": false, "errorCode": "file_not_found"], "List the shared folder"),
            (["ok": false, "errorCode": "file_too_large"], "smaller file"),
        ]
        for (changes, guidance) in cases {
            let result = try await fetchFixture(name: name, changes: changes)
            XCTAssertTrue(result.isError)
            XCTAssertTrue(result.text.contains(guidance), result.text)
            XCTAssertFalse(result.text.contains("YWJj"))
            XCTAssertEqual(try Data(contentsOf: file), Data("abc".utf8))
        }
        let result = try await fetchFixture(name: name)
        let receipt = try TestJSON.decodeObject(result.text)
        let secondFolder = root.appendingPathComponent(try XCTUnwrap(receipt["share_id"] as? String))
        defer { try? FileManager.default.removeItem(at: secondFolder) }
        XCTAssertNotEqual(folder, secondFolder)
        XCTAssertEqual(receipt["name"] as? String, name)
        XCTAssertEqual(try Data(contentsOf: file), Data("abc".utf8))
        XCTAssertEqual(try Data(contentsOf: secondFolder.appendingPathComponent(name)), Data("abc".utf8))
    }

    func testShareReceivedDocumentOpensSystemSheetAndRejectsExpiredOrInvalidIDs() async throws {
        let config = try XCTUnwrap(MacForwardConfig(urlString: "http://localhost:47210", token: "fixture"))
        try MacForwardStore.save(config, in: isolated.storage)
        let transport = ScriptedMacTransport { request in
            switch request.json?["method"] as? String {
            case "initialize", "tools/list":
                return ScriptedMacTransport.mcpProbeResponse(for: request, toolNames: ["fetch_mac_file"])
            default:
                throw URLError(.unsupportedURL)
            }
        }
        let runtime = MacForwardRuntime(client: MacForwardClient(transport: transport))
        let session = await runtime.discoverSession(storage: isolated.storage)
        XCTAssertFalse(runtime.handlesTool("share_received_file"))
        runtime.activateSession(session)
        XCTAssertTrue(runtime.handlesTool("share_received_file"))
        XCTAssertTrue(session.registeredToolNames.contains("share_received_file"))
        XCTAssertTrue(session.voiceToolDefinitions().contains { $0["name"] as? String == "share_received_file" })
        let result = try await fetchFixture(name: "Trip Notes.txt")
        let receipt = try TestJSON.decodeObject(result.text)
        let id = try XCTUnwrap(receipt["share_id"] as? String)
        let folder = AppFiles.support.appendingPathComponent("MacReceivedFiles").appendingPathComponent(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        let args = #"{"share_id":"\#(id)"}"#
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first)
        func attachScreen(_ name: String) {
            let image = TestWindowHost.renderImage(of: window)
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        attachScreen("Before sharing the document")
        let (message, failed, _) = await runtime.callTool(name: "share_received_file", arguments: args, storage: isolated.storage)
        XCTAssertFalse(failed, message)
        var top = try XCTUnwrap(window.rootViewController)
        while let child = top.presentedViewController { top = child }
        let sheet = try XCTUnwrap(top as? UIActivityViewController)
        attachScreen("System share sheet")
        await withCheckedContinuation { done in sheet.dismiss(animated: false) { done.resume() } }

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: folder.path)
        let (expired, rejected, _) = await runtime.callTool(name: "share_received_file", arguments: args, storage: isolated.storage)
        XCTAssertTrue(rejected)
        XCTAssertTrue(expired.contains("Fetch it again"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let (_, invalid, _) = await runtime.callTool(name: "share_received_file",
            arguments: #"{"share_id":"../PokiSetup"}"#, storage: isolated.storage)
        XCTAssertTrue(invalid)
    }

    private func fetchFixture(name: String, changes: [String: Any] = [:],
                              receiver: MacForwardFileReceiver = MacForwardFileReceiver()) async throws -> MacForwardToolCallResult {
        let fileID = "desktop/\(name)"
        var payload: [String: Any] = [
            "ok": true, "fileId": fileID, "name": name, "size": 3,
            "mimeType": "text/plain", "category": "document",
            "sha256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            "contentBase64": "YWJj",
        ]
        payload.merge(changes) { _, changed in changed }
        let text = try TestJSON.encodeString(payload)
        let transport = ScriptedMacTransport { request in
            ScriptedMacTransport.sseResponse(url: request.url, object: [
                "jsonrpc": "2.0", "id": 1,
                "result": ["content": [["type": "text", "text": text]], "isError": payload["ok"] as? Bool == false],
            ])
        }
        let config = try XCTUnwrap(MacForwardConfig(urlString: "http://localhost:47210", token: "fixture"))
        return try await MacForwardClient(transport: transport, fileReceiver: receiver).callTool(
            remoteName: "fetch_mac_file", argumentsJSON: #"{"fileId":"\#(fileID)"}"#, config: config
        )
    }

    func testMacForwardConfigPersistsTokenOnlyInKeychainAndRedactsSecrets() throws {
        let fixtureToken = "poki_0000000000000001.fixture-token-redacted"
        XCTAssertNil(MacForwardEndpoint(string: "ftp://192.168.1.10:47210/mcp"))
        XCTAssertNil(MacForwardEndpoint(string: "http://user:pass@192.168.1.10:47210/mcp"))
        XCTAssertNil(MacForwardEndpoint(string: "http://192.168.1.10:47210/mcp?token=abc"))
        XCTAssertNil(MacForwardConfig(urlString: "http://192.168.1.10:47210", token: "bad\r\nX-Injected: 1"))
        XCTAssertNil(MacForwardConfig(urlString: "http://192.168.1.10:47210", token: "   "))

        let normalized = try XCTUnwrap(MacForwardConfig(urlString: "http://192.168.1.10:47210/", token: fixtureToken, label: "Studio Mac"))
        XCTAssertEqual(normalized.endpoint.mcpURL.absoluteString, "http://192.168.1.10:47210/mcp")
        XCTAssertEqual(normalized.endpoint.pairExchangeURL?.absoluteString, "http://192.168.1.10:47210/pair/exchange")
        XCTAssertFalse(normalized.description.contains(fixtureToken))
        XCTAssertFalse(VoiceDirect.scrubSecrets("Auth failed with \(fixtureToken) and Bearer \(fixtureToken)").contains(fixtureToken))

        try MacForwardStore.save(normalized, in: isolated.storage)
        XCTAssertEqual(MacForwardStore.load(in: isolated.storage), normalized)

        let defaultsDump = isolated.defaults.dictionaryRepresentation().description
        XCTAssertFalse(defaultsDump.contains(fixtureToken), "Bearer token must never be stored in UserDefaults")

        MacForwardStore.clear(in: isolated.storage)
        XCTAssertNil(MacForwardStore.load(in: isolated.storage))
    }

    func testMacForwardDiscoversAndForwardsToolsThroughVoiceDirectAndVoiceModel() async throws {
        let storage = isolated.storage
        XCTAssertEqual(
            (VoiceDirect.session(in: storage)["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String },
            VoiceDirect.localTools
        )
        XCTAssertFalse((VoiceDirect.session(in: storage)["instructions"] as? String ?? "").contains("# Mac"))

        let fixtureBearer = "poki_0000000000000002.fixture-bearer-token"
        let config = try XCTUnwrap(MacForwardConfig(urlString: "http://192.168.1.42:47210/mcp", token: fixtureBearer, label: "Studio"))
        try MacForwardStore.save(config, in: storage)
        try ModelKeys.save("sk-test", for: .openai, storage: storage)
        VoiceDirect.setEnabled(true, in: storage)

        var receivedArguments: [String: Any]?
        let transport = ScriptedMacTransport { request in
            XCTAssertEqual(request.url.absoluteString, "http://192.168.1.42:47210/mcp")
            XCTAssertEqual(request.headers["Authorization"], "Bearer \(fixtureBearer)")
            XCTAssertNil(request.headers["Origin"])
            let body = request.json
            let method = body?["method"] as? String ?? ""
            let id = body?["id"] as? Int ?? 1
            switch method {
            case "initialize":
                return ScriptedMacTransport.sseResponse(
                    url: request.url,
                    object: [
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": [
                            "protocolVersion": "2025-06-18",
                            "capabilities": ["tools": [:]],
                            "serverInfo": ["name": "poki-cli", "version": "0.1.0"],
                        ],
                    ]
                )
            case "tools/list":
                return ScriptedMacTransport.sseResponse(
                    url: request.url,
                    object: [
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": [
                            "tools": [
                                [
                                    "name": "transfer_latest_quote",
                                    "description": "Transfer the latest quote from demo mail into Numbers and verify readback.",
                                    "inputSchema": [
                                        "$schema": "https://json-schema.org/draft/2020-12/schema",
                                        "type": "object",
                                        "properties": [
                                            "mode": ["type": "string", "enum": ["background", "demo"]],
                                            "numbersDocName": ["type": "string"],
                                        ],
                                        "additionalProperties": false,
                                    ],
                                ],
                                [
                                    "name": "read_spreadsheet_cell",
                                    "description": "Read one cell from the demo spreadsheet on Mac.",
                                    "inputSchema": [
                                        "type": "object",
                                        "properties": ["cell": ["type": "string"]],
                                        "required": ["cell"],
                                    ],
                                ],
                                [
                                    "name": "look",
                                    "description": "Inspect the active Mac window.",
                                    "inputSchema": ["type": "object", "properties": [:]],
                                ],
                            ],
                        ],
                    ]
                )
            case "tools/call":
                let params = body?["params"] as? [String: Any]
                let toolName = params?["name"] as? String
                receivedArguments = params?["arguments"] as? [String: Any]
                if toolName == "read_spreadsheet_cell" {
                    return ScriptedMacTransport.jsonResponse(
                        url: request.url,
                        status: 200,
                        object: [
                            "jsonrpc": "2.0",
                            "id": id,
                            "result": [
                                "content": [["type": "text", "text": #"{"ok":true,"cell":"A2","value":"QT-9101"}"#]],
                                "isError": false,
                            ],
                        ]
                    )
                }
                return ScriptedMacTransport.sseResponse(
                    url: request.url,
                    object: [
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": [
                            "content": [["type": "text", "text": #"{"ok":true,"status":"completed","verification":"verified","cells":{"A2":"QT-9101","B2":"Northstar Components","C2":"Optical Lidar Module","D2":"4820.00"},"focusPreserved":true}"#]],
                            "isError": false,
                        ],
                    ]
                )
            default:
                XCTFail("Unexpected MCP method: \(method)")
                return ScriptedMacTransport.jsonResponse(url: request.url, status: 400, object: [:])
            }
        }

        URLProtocol.registerClass(MacForwardOpenAIStub.self)
        MacForwardOpenAIStub.reset()
        defer { URLProtocol.unregisterClass(MacForwardOpenAIStub.self) }

        let marker = UUID().uuidString
        AppLog.shared.add("test", marker)

        let (voice, time, fakeLink) = TestAppFactory.makeFakeConnectionVoice(
            phoneTool: { _, _, _ in ("phone tool should not be called", true, nil) },
            transport: transport,
            storage: storage
        )

        await voice.start(microphone: false)
        defer { voice.stop() }
        fakeLink().play(["type": "session.created"])
        await time.settle()

        let capturedSession = try XCTUnwrap(MacForwardOpenAIStub.capturedRealtimeSession)
        let sessionTools = try XCTUnwrap(capturedSession["tools"] as? [[String: Any]])
        let toolNames = sessionTools.compactMap { $0["name"] as? String }
        XCTAssertTrue(toolNames.contains("transfer_latest_quote"), "Mac tool must be registered in voice session tools: \(toolNames)")
        XCTAssertTrue(toolNames.contains("read_spreadsheet_cell"))
        XCTAssertTrue(toolNames.contains("mac_look"), "Colliding Mac tool name must be disambiguated without overriding phone look")
        let transferTool = try XCTUnwrap(sessionTools.first { $0["name"] as? String == "transfer_latest_quote" })
        let transferParams = try XCTUnwrap(transferTool["parameters"] as? [String: Any])
        XCTAssertNil(transferParams["$schema"], "$schema must be stripped for OpenAI Realtime compatibility")
        let instructions = try XCTUnwrap(capturedSession["instructions"] as? String)
        XCTAssertTrue(instructions.contains("# Mac"))

        fakeLink().play([
            "type": "response.output_item.done",
            "item": [
                "type": "function_call",
                "call_id": "call-read-cell",
                "name": "read_spreadsheet_cell",
                "arguments": #"{"cell":"A2"}"#,
            ],
        ])
        await time.settle()

        XCTAssertEqual(receivedArguments?["cell"] as? String, "A2")
        let readOutputEvent = try XCTUnwrap(fakeLink().sent.first {
            ($0["item"] as? [String: Any])?["call_id"] as? String == "call-read-cell"
        })
        let readOutputText = try XCTUnwrap((readOutputEvent["item"] as? [String: Any])?["output"] as? String)
        XCTAssertTrue(readOutputText.contains("QT-9101"), readOutputText)
        XCTAssertEqual(voice.calls.first(where: { $0.id == "call-read-cell" })?.state, .done)

        fakeLink().play([
            "type": "response.output_item.done",
            "item": [
                "type": "function_call",
                "call_id": "call-transfer-quote",
                "name": "transfer_latest_quote",
                "arguments": #"{"mode":"background","numbersDocName":"quotes-demo.numbers"}"#,
            ],
        ])
        await time.settle()

        XCTAssertEqual(receivedArguments?["mode"] as? String, "background")
        XCTAssertEqual(receivedArguments?["numbersDocName"] as? String, "quotes-demo.numbers")
        let transferOutputEvent = try XCTUnwrap(fakeLink().sent.first {
            ($0["item"] as? [String: Any])?["call_id"] as? String == "call-transfer-quote"
        })
        let transferOutputText = try XCTUnwrap((transferOutputEvent["item"] as? [String: Any])?["output"] as? String)
        XCTAssertTrue(transferOutputText.contains("Northstar Components"), transferOutputText)
        XCTAssertTrue(transferOutputText.contains("4820.00"), transferOutputText)
        XCTAssertEqual(voice.calls.first(where: { $0.id == "call-transfer-quote" })?.state, .done)

        let liveSDP = try await VoiceDirect.exchangeLiveOffer("sdp-offer", model: "gpt-live-1.1", apiKey: "sk-test", macTools: voice.macForward.sessionSnapshot)
        XCTAssertEqual(liveSDP, "sdp-live-mac-answer")
        let liveSession = try XCTUnwrap(MacForwardOpenAIStub.capturedLiveSession)
        let liveBackendTools = try XCTUnwrap(((liveSession["delegation"] as? [String: Any])?["responses"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertTrue(liveBackendTools.contains { $0["name"] as? String == "transfer_latest_quote" })

        let logs = AppLog.shared.lines.drop(while: { !$0.hasSuffix(marker) }).joined(separator: "\n")
        XCTAssertFalse(logs.contains(fixtureBearer), "Bearer token must never appear in AppLog")
    }

    func testMacForwardFailureModesReportHonestlyWithoutFakingSuccessOrRetryingOtherHosts() async throws {
        let storage = isolated.storage
        let configuredURL = "http://192.168.1.99:47210/mcp"
        let fixtureBearer = "poki_0000000000000003.fixture-failure-token"
        try ModelKeys.save("sk-test", for: .openai, storage: storage)
        VoiceDirect.setEnabled(true, in: storage)

        URLProtocol.registerClass(MacForwardOpenAIStub.self)
        defer { URLProtocol.unregisterClass(MacForwardOpenAIStub.self) }

        let marker = UUID().uuidString
        AppLog.shared.add("test", marker)

        do {
            try MacForwardStore.save(try XCTUnwrap(MacForwardConfig(urlString: configuredURL, token: fixtureBearer)), in: storage)
            let unreachableTransport = ScriptedMacTransport { _ in
                throw URLError(.cannotConnectToHost)
            }
            let (voice, time, fakeLink) = TestAppFactory.makeFakeConnectionVoice(transport: unreachableTransport, storage: storage)

            await voice.start(microphone: false)
            fakeLink().play(["type": "session.created"])
            await time.settle()

            XCTAssertEqual(voice.macForward.sessionSnapshot.registeredToolNames, [MacForwardSessionSnapshot.fallbackToolName])
            fakeLink().play([
                "type": "response.output_item.done",
                "item": [
                    "type": "function_call",
                    "call_id": "call-down",
                    "name": MacForwardSessionSnapshot.fallbackToolName,
                    "arguments": #"{"request":"transfer latest quote"}"#,
                ],
            ])
            await time.settle()

            let call = try XCTUnwrap(voice.calls.first(where: { $0.id == "call-down" }))
            XCTAssertEqual(call.state, .failed)
            XCTAssertTrue(call.output.contains("Could not connect to the paired Mac"), call.output)
            XCTAssertFalse(call.output.contains(fixtureBearer))
            XCTAssertTrue(unreachableTransport.requests.allSatisfy { $0.url.absoluteString == configuredURL },
                          "Must never retry any address other than the configured Mac URL")
            XCTAssertEqual(unreachableTransport.requests.count, 2, "One discovery attempt and one call-time probe only")
            voice.stop()
        }

        do {
            let wrongFixture = "poki_0000000000000000.fixture-wrong-token"
            try MacForwardStore.save(try XCTUnwrap(MacForwardConfig(urlString: configuredURL, token: wrongFixture)), in: storage)
            let authFailTransport = ScriptedMacTransport { request in
                ScriptedMacTransport.mcpUnauthorizedResponse(url: request.url)
            }
            let (voice, time, fakeLink) = TestAppFactory.makeFakeConnectionVoice(transport: authFailTransport, storage: storage)

            await voice.start(microphone: false)
            fakeLink().play(["type": "session.created"])
            await time.settle()

            fakeLink().play([
                "type": "response.output_item.done",
                "item": [
                    "type": "function_call",
                    "call_id": "call-wrong-token",
                    "name": MacForwardSessionSnapshot.fallbackToolName,
                    "arguments": #"{"request":"read cell"}"#,
                ],
            ])
            await time.settle()

            let call = try XCTUnwrap(voice.calls.first(where: { $0.id == "call-wrong-token" }))
            XCTAssertEqual(call.state, .failed)
            XCTAssertTrue(call.output.contains("HTTP 401"), call.output)
            XCTAssertTrue(call.output.localizedCaseInsensitiveContains("unauthorized") || call.output.localizedCaseInsensitiveContains("authorization"), call.output)
            XCTAssertFalse(call.output.contains(wrongFixture))
            XCTAssertTrue(authFailTransport.requests.allSatisfy { $0.url.absoluteString == configuredURL })
            voice.stop()
        }

        do {
            try MacForwardStore.save(try XCTUnwrap(MacForwardConfig(urlString: configuredURL, token: fixtureBearer)), in: storage)
            let revokeTransport = ScriptedMacTransport { request in
                let method = request.json?["method"] as? String ?? ""
                let id = request.json?["id"] as? Int ?? 1
                switch method {
                case "initialize":
                    return ScriptedMacTransport.mcpProbeResponse(for: request, toolNames: [])
                case "tools/list":
                    return ScriptedMacTransport.jsonResponse(url: request.url, status: 200, object: [
                        "jsonrpc": "2.0", "id": id,
                        "result": ["tools": [["name": "transfer_latest_quote", "description": "Transfer quote", "inputSchema": ["type": "object", "properties": [:]]]]],
                    ])
                default:
                    return ScriptedMacTransport.mcpUnauthorizedResponse(url: request.url)
                }
            }
            let (voice, time, fakeLink) = TestAppFactory.makeFakeConnectionVoice(transport: revokeTransport, storage: storage)

            await voice.start(microphone: false)
            fakeLink().play(["type": "session.created"])
            await time.settle()

            fakeLink().play([
                "type": "response.output_item.done",
                "item": [
                    "type": "function_call",
                    "call_id": "call-revoked",
                    "name": "transfer_latest_quote",
                    "arguments": "{}",
                ],
            ])
            await time.settle()

            let call = try XCTUnwrap(voice.calls.first(where: { $0.id == "call-revoked" }))
            XCTAssertEqual(call.state, .failed)
            XCTAssertTrue(call.output.contains("HTTP 401"), call.output)
            XCTAssertTrue(call.output.contains("revoked"), call.output)
            XCTAssertFalse(call.output.contains(fixtureBearer))
            XCTAssertTrue(revokeTransport.requests.allSatisfy { $0.url.absoluteString == configuredURL })

            let countBeforeUnpair = revokeTransport.requests.count
            MacForwardStore.clear(in: storage)
            fakeLink().play([
                "type": "response.output_item.done",
                "item": [
                    "type": "function_call",
                    "call_id": "call-unpaired",
                    "name": "transfer_latest_quote",
                    "arguments": "{}",
                ],
            ])
            await time.settle()
            let unpairedCall = try XCTUnwrap(voice.calls.first(where: { $0.id == "call-unpaired" }))
            XCTAssertEqual(unpairedCall.state, .failed)
            XCTAssertTrue(unpairedCall.output.contains("No paired Mac"), unpairedCall.output)
            XCTAssertEqual(revokeTransport.requests.count, countBeforeUnpair)
            voice.stop()
        }

        do {
            try MacForwardStore.save(try XCTUnwrap(MacForwardConfig(urlString: configuredURL, token: fixtureBearer)), in: storage)
            let redirectTransport = ScriptedMacTransport { request in
                ScriptedMacTransport.jsonResponse(
                    url: request.url,
                    status: 302,
                    object: [:],
                    headers: ["Location": "http://10.0.0.5:47210/mcp"]
                )
            }
            let client = MacForwardClient(transport: redirectTransport)
            do {
                _ = try await client.discoverTools(config: try XCTUnwrap(MacForwardStore.load(in: storage)), reservedNames: [])
                XCTFail("Expected redirect to be blocked")
            } catch let error as MacForwardError {
                XCTAssertEqual(error, .redirectBlocked(host: "192.168.1.99:47210"))
            }
            XCTAssertEqual(redirectTransport.requests.count, 1)
            XCTAssertEqual(redirectTransport.requests[0].url.absoluteString, configuredURL)
        }

        let logs = AppLog.shared.lines.drop(while: { !$0.hasSuffix(marker) }).joined(separator: "\n")
        XCTAssertFalse(logs.contains(fixtureBearer), "Bearer token must never leak into AppLog")
        XCTAssertFalse(logs.contains("fixture-wrong-token"), "Wrong Bearer token must never leak into AppLog")
    }

    func testPairingCodeExchangeSavesValidatedMacForwardConfigAndRejectsReuse() async throws {
        let storage = isolated.storage
        let mintedFixture = "poki_0000000000000004.fixture-paired-token"
        let pairingCode = "ABCD-EFGH-JKLM"
        var exchangedOnce = false

        let transport = ScriptedMacTransport { request in
            XCTAssertEqual(request.url.absoluteString, "http://192.168.1.103:47210/pair/exchange")
            XCTAssertNil(request.headers["Origin"], "Pairing request must not include an Origin header")
            if !exchangedOnce {
                exchangedOnce = true
                return ScriptedMacTransport.pairExchangeSuccess(
                    url: request.url, token: mintedFixture, tokenId: "0000000000000004", label: "Test iPhone"
                )
            }
            return ScriptedMacTransport.pairExchangeFailure(
                url: request.url, errorCode: "code_already_used", errorMessage: "Pairing code rejected."
            )
        }

        let voice = TestAppFactory.makeVoice(transport: transport, storage: storage)

        let baseURL = try XCTUnwrap(URL(string: "http://192.168.1.103:47210"))
        let saved = try await voice.pairMacForward(baseURL: baseURL, code: pairingCode, label: "Test iPhone")
        XCTAssertEqual(saved.endpoint.mcpURL.absoluteString, "http://192.168.1.103:47210/mcp")
        XCTAssertEqual(saved.token, mintedFixture)
        XCTAssertEqual(voice.macForwardConfig, saved)

        do {
            _ = try await voice.pairMacForward(baseURL: baseURL, code: pairingCode, label: "Second iPhone")
            XCTFail("Expected reused pairing code to be rejected")
        } catch let error as MacForwardError {
            XCTAssertEqual(error, .pairingRejected(code: "code_already_used", statusCode: 401))
        }
    }

    func testMacForwardFallbackRecoveryReportsRestartHonestlyAndNeverFallsThroughToPhoneTool() async throws {
        let storage = isolated.storage
        let configuredURL = "http://192.168.1.99:47210/mcp"
        let fixtureBearer = "poki_0000000000000005.fixture-recovery-token"
        try MacForwardStore.save(try XCTUnwrap(MacForwardConfig(urlString: configuredURL, token: fixtureBearer)), in: storage)
        try ModelKeys.save("sk-test", for: .openai, storage: storage)
        VoiceDirect.setEnabled(true, in: storage)

        let stateLock = NSLock()
        var macReachable = false
        var toolCallCount = 0

        let transport = ScriptedMacTransport { request in
            let reachable = stateLock.withLock { macReachable }
            guard reachable else {
                throw URLError(.cannotConnectToHost)
            }
            let body = request.json
            let method = body?["method"] as? String ?? ""
            let id = body?["id"] as? Int ?? 1
            switch method {
            case "initialize":
                return ScriptedMacTransport.jsonResponse(url: request.url, status: 200, object: [
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": ["protocolVersion": "2025-06-18", "capabilities": ["tools": [:]]],
                ])
            case "tools/list":
                return ScriptedMacTransport.jsonResponse(url: request.url, status: 200, object: [
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": [
                        "tools": [
                            [
                                "name": "transfer_latest_quote",
                                "description": "Transfer the latest quote into Numbers.",
                                "inputSchema": ["type": "object", "properties": [:]],
                            ],
                        ],
                    ],
                ])
            case "tools/call":
                stateLock.withLock { toolCallCount += 1 }
                return ScriptedMacTransport.jsonResponse(url: request.url, status: 200, object: [
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": [
                        "content": [["type": "text", "text": #"{"ok":true,"status":"completed","verification":"verified"}"#]],
                        "isError": false,
                    ],
                ])
            default:
                XCTFail("Unexpected MCP method: \(method)")
                return ScriptedMacTransport.jsonResponse(url: request.url, status: 400, object: [:])
            }
        }

        URLProtocol.registerClass(MacForwardOpenAIStub.self)
        MacForwardOpenAIStub.reset()
        defer { URLProtocol.unregisterClass(MacForwardOpenAIStub.self) }

        let (voice, time, fakeLink) = TestAppFactory.makeFakeConnectionVoice(
            phoneTool: { _, _, _ in ("phone tool should not be called", true, nil) },
            transport: transport,
            storage: storage
        )

        await voice.start(microphone: false)
        defer { voice.stop() }
        fakeLink().play(["type": "session.created"])
        await time.settle()

        XCTAssertEqual(voice.macForward.sessionSnapshot.registeredToolNames, [MacForwardSessionSnapshot.fallbackToolName])
        XCTAssertTrue(voice.macForward.handlesTool(MacForwardSessionSnapshot.fallbackToolName))

        stateLock.withLock { macReachable = true }

        fakeLink().play([
            "type": "response.output_item.done",
            "item": [
                "type": "function_call",
                "call_id": "call-recover-1",
                "name": MacForwardSessionSnapshot.fallbackToolName,
                "arguments": #"{"request":"transfer latest quote"}"#,
            ],
        ])
        await time.settle()

        let firstCall = try XCTUnwrap(voice.calls.first(where: { $0.id == "call-recover-1" }))
        XCTAssertEqual(firstCall.state, .failed)
        XCTAssertTrue(firstCall.output.localizedCaseInsensitiveContains("reachable"), firstCall.output)
        XCTAssertTrue(firstCall.output.contains("transfer_latest_quote"), firstCall.output)
        XCTAssertTrue(firstCall.output.localizedCaseInsensitiveContains("restart"), firstCall.output)
        XCTAssertFalse(firstCall.output.localizedCaseInsensitiveContains("repeat the request"), firstCall.output)
        XCTAssertFalse(firstCall.output.localizedCaseInsensitiveContains("retry on the next turn"), firstCall.output)
        XCTAssertFalse(firstCall.output.contains("is not a phone tool"), firstCall.output)
        XCTAssertFalse(firstCall.output.contains(fixtureBearer))
        XCTAssertTrue(voice.macForward.handlesTool(MacForwardSessionSnapshot.fallbackToolName))
        XCTAssertEqual(stateLock.withLock { toolCallCount }, 0)

        fakeLink().play([
            "type": "response.output_item.done",
            "item": [
                "type": "function_call",
                "call_id": "call-recover-2",
                "name": MacForwardSessionSnapshot.fallbackToolName,
                "arguments": #"{"request":"transfer latest quote again"}"#,
            ],
        ])
        await time.settle()

        let secondCall = try XCTUnwrap(voice.calls.first(where: { $0.id == "call-recover-2" }))
        XCTAssertEqual(secondCall.state, .failed, "Repeated mac_action in the same session must stay failed, not done")
        XCTAssertFalse(secondCall.output.contains("is not a phone tool"), secondCall.output)
        XCTAssertTrue(secondCall.output.localizedCaseInsensitiveContains("restart"), secondCall.output)
        XCTAssertFalse(secondCall.output.localizedCaseInsensitiveContains("repeat the request"), secondCall.output)
        XCTAssertFalse(secondCall.output.contains(fixtureBearer))

        stateLock.withLock { macReachable = false }
        fakeLink().play([
            "type": "response.output_item.done",
            "item": [
                "type": "function_call",
                "call_id": "call-recover-3-down",
                "name": MacForwardSessionSnapshot.fallbackToolName,
                "arguments": #"{"request":"transfer latest quote"}"#,
            ],
        ])
        await time.settle()

        let thirdCall = try XCTUnwrap(voice.calls.first(where: { $0.id == "call-recover-3-down" }))
        XCTAssertEqual(thirdCall.state, .failed)
        XCTAssertTrue(thirdCall.output.contains("Could not connect to the paired Mac"), thirdCall.output)
        XCTAssertFalse(thirdCall.output.contains("is not a phone tool"), thirdCall.output)

        voice.stop()
        stateLock.withLock { macReachable = true }

        await voice.start(microphone: false)
        fakeLink().play(["type": "session.created"])
        await time.settle()

        XCTAssertEqual(voice.macForward.sessionSnapshot.registeredToolNames, ["transfer_latest_quote"])
        XCTAssertFalse(voice.macForward.handlesTool(MacForwardSessionSnapshot.fallbackToolName))
        XCTAssertTrue(voice.macForward.handlesTool("transfer_latest_quote"))

        fakeLink().play([
            "type": "response.output_item.done",
            "item": [
                "type": "function_call",
                "call_id": "call-after-restart",
                "name": "transfer_latest_quote",
                "arguments": "{}",
            ],
        ])
        await time.settle()

        let restartedCall = try XCTUnwrap(voice.calls.first(where: { $0.id == "call-after-restart" }))
        XCTAssertEqual(restartedCall.state, .done)
        XCTAssertTrue(restartedCall.output.contains("verified"), restartedCall.output)
        XCTAssertEqual(stateLock.withLock { toolCallCount }, 1)

        MacForwardStore.clear(in: storage)
        for callID in ["call-unpaired-1", "call-unpaired-2"] {
            fakeLink().play([
                "type": "response.output_item.done",
                "item": [
                    "type": "function_call",
                    "call_id": callID,
                    "name": "transfer_latest_quote",
                    "arguments": "{}",
                ],
            ])
            await time.settle()
            let unpairedCall = try XCTUnwrap(voice.calls.first(where: { $0.id == callID }))
            XCTAssertEqual(unpairedCall.state, .failed, callID)
            XCTAssertTrue(unpairedCall.output.contains("No paired Mac"), unpairedCall.output)
            XCTAssertFalse(unpairedCall.output.contains("is not a phone tool"), unpairedCall.output)
        }
    }

    func testMacForwardToolDescriptionsFollowPokiLanguage() {
        let saved = AppLocalization.shared.preference
        defer { AppLocalization.shared.preference = saved }

        let cases: [(language: String, transfer: String, checking: String)] = [
            ("en", "Running on Mac: transfer latest quote", "Checking paired Mac"),
            ("vi", "Đang chạy trên Mac: chuyển báo giá mới nhất", "Đang kiểm tra Mac đã ghép nối"),
        ]

        for expected in cases {
            AppLocalization.shared.preference = expected.language
            XCTAssertEqual(MacForwardRuntime.describeTool("transfer_latest_quote"), expected.transfer, expected.language)
            XCTAssertEqual(MacForwardRuntime.describeTool(MacForwardSessionSnapshot.fallbackToolName), expected.checking, expected.language)
            XCTAssertEqual(MacForwardRuntime.describeTool("read_spreadsheet_cell"), "read_spreadsheet_cell", expected.language)
        }
    }

    func testMacPairingLinkRejectsMissingOrInvalidParametersWithoutSendingRequests() async throws {
        let storage = isolated.storage
        let transport = ScriptedMacTransport { request in
            XCTFail("No HTTP request may be sent for invalid or incomplete pairing link: \(request.url)")
            return ScriptedMacTransport.jsonResponse(url: request.url, status: 500, object: [:])
        }
        let voice = TestAppFactory.makeVoice(transport: transport, storage: storage)

        for nonPairing in [
            "poki://voice",
            "poki://pairing?url=http%3A%2F%2F192.168.1.10%3A4000%2Fp.plist",
            "https://example.com/pair-mac?url=http%3A%2F%2F192.168.1.10%3A47210&code=ABCD-EFGH-JKLM",
        ] {
            let url = try XCTUnwrap(URL(string: nonPairing))
            XCTAssertNil(voice.handleMacPairingLink(url, autoDismissAfter: nil), nonPairing)
            XCTAssertEqual(voice.macForward.pairingStatus, .idle, nonPairing)
        }

        let invalidCases: [(raw: String, expected: MacForwardPairingLinkError)] = [
            ("poki://pair-mac", .missingURL),
            ("poki://pair-mac?code=ABCD-EFGH-JKLM", .missingURL),
            ("poki://pair-mac?url=&code=ABCD-EFGH-JKLM", .missingURL),
            ("poki://pair-mac?url=ftp%3A%2F%2F192.168.1.10%3A47210&code=ABCD-EFGH-JKLM", .invalidURL),
            ("poki://pair-mac?url=javascript%3Aalert(1)&code=ABCD-EFGH-JKLM", .invalidURL),
            ("poki://pair-mac?url=http%3A%2F%2Fuser%3Apass%40192.168.1.10%3A47210&code=ABCD-EFGH-JKLM", .invalidURL),
            ("poki://pair-mac?url=http%3A%2F%2F192.168.1.10%3A47210%3Fx%3D1&code=ABCD-EFGH-JKLM", .invalidURL),
            ("poki://pair-mac?url=http%3A%2F%2F192.168.1.10%3A0&code=ABCD-EFGH-JKLM", .invalidURL),
            ("poki://pair-mac?url=http%3A%2F%2F192.168.1.10%3A47210%2Fother%2Fpath&code=ABCD-EFGH-JKLM", .invalidURL),
            ("poki://pair-mac?url=not-a-url&code=ABCD-EFGH-JKLM", .invalidURL),
            ("poki://pair-mac?url=http%3A%2F%2F192.168.1.10%3A47210", .missingCode),
            ("poki://pair-mac?url=http%3A%2F%2F192.168.1.10%3A47210&code=", .missingCode),
            ("poki://pair-mac?url=http%3A%2F%2F192.168.1.10%3A47210&code=ab", .invalidCode),
            ("poki://pair-mac?url=http%3A%2F%2F192.168.1.10%3A47210&code=ABCD%0D%0AX-Bad", .invalidCode),
            ("poki://pair-mac?url=http%3A%2F%2F192.168.1.10%3A47210&code=ABCD/../../etc", .invalidCode),
        ]

        for entry in invalidCases {
            let url = try XCTUnwrap(URL(string: entry.raw), entry.raw)
            let task = try XCTUnwrap(voice.handleMacPairingLink(url, autoDismissAfter: nil), entry.raw)
            let status = await task.value
            XCTAssertEqual(status, .failed(.link(entry.expected)), entry.raw)
            XCTAssertEqual(voice.macForward.pairingStatus, .failed(.link(entry.expected)), entry.raw)
            XCTAssertNil(MacForwardStore.load(in: storage), entry.raw)
        }

        let existing = try XCTUnwrap(
            MacForwardConfig(
                urlString: "http://192.168.1.50:47210/mcp",
                token: "poki_0000000000000006.fixture-existing-token",
                label: "Saved Mac"
            )
        )
        try MacForwardStore.save(existing, in: storage)
        let badLink = try XCTUnwrap(URL(string: "poki://pair-mac?url=ftp%3A%2F%2Fevil.invalid&code=ABCD-EFGH-JKLM"))
        _ = await voice.handleMacPairingLink(badLink, autoDismissAfter: nil)?.value
        XCTAssertEqual(MacForwardStore.load(in: storage), existing)
        XCTAssertTrue(transport.requests.isEmpty, "Invalid pairing links must never send network requests")
    }

    func testMacPairingLinkPairsOnceSavesMacNameAndRejectsReusedCodeWithoutSavingToken() async throws {
        let storageFirst = isolated.storage
        let isolatedSecond = try IsolatedTestStorage(prefix: "mac-forward-reuse")
        defer { try? isolatedSecond.tearDown() }
        let storageSecond = isolatedSecond.storage

        let pairingCode = "K7M2-P9Q4-R8T6"
        let mintedFixture = "poki_0000000000000007.fixture-qr-paired-token"
        let pairingURL = try XCTUnwrap(
            URL(string: "poki://pair-mac?url=http%3A%2F%2F192.168.1.103%3A47210&code=\(pairingCode)&name=Studio%20Mac")
        )

        let lock = NSLock()
        var mode = "live"
        var usedOnce = false

        let transport = ScriptedMacTransport { request in
            XCTAssertEqual(request.url.absoluteString, "http://192.168.1.103:47210/pair/exchange")
            XCTAssertNil(request.headers["Origin"])
            let currentMode = lock.withLock { mode }
            switch currentMode {
            case "live":
                let isFirst = lock.withLock { () -> Bool in
                    if !usedOnce {
                        usedOnce = true
                        return true
                    }
                    return false
                }
                if isFirst {
                    return ScriptedMacTransport.pairExchangeSuccess(
                        url: request.url, token: mintedFixture, tokenId: "0000000000000007", label: "iPhone", macName: "Studio Mac"
                    )
                }
                return ScriptedMacTransport.pairExchangeFailure(
                    url: request.url, errorCode: "code_already_used", errorMessage: "Pairing code rejected."
                )
            case "expired":
                return ScriptedMacTransport.pairExchangeFailure(
                    url: request.url, errorCode: "expired_code", errorMessage: "Pairing code rejected."
                )
            case "invalid":
                return ScriptedMacTransport.pairExchangeFailure(
                    url: request.url, errorCode: "invalid_code", errorMessage: "Pairing code rejected."
                )
            case "rate_limited":
                return ScriptedMacTransport.pairExchangeFailure(
                    url: request.url, status: 429, errorCode: "rate_limited", errorMessage: "Too many failed pairing attempts."
                )
            case "unreachable":
                throw URLError(.cannotConnectToHost)
            case "redirect":
                return ScriptedMacTransport.jsonResponse(
                    url: request.url,
                    status: 302,
                    object: [:],
                    headers: ["Location": "http://10.0.0.9:47210/pair/exchange"]
                )
            default:
                XCTFail("Unexpected mode \(currentMode)")
                return ScriptedMacTransport.jsonResponse(url: request.url, status: 500, object: [:])
            }
        }

        let marker = UUID().uuidString
        AppLog.shared.add("test", marker)

        let voiceFirst = TestAppFactory.makeVoice(transport: transport, storage: storageFirst)

        let firstStatus = await voiceFirst.handleMacPairingLink(pairingURL, autoDismissAfter: nil)?.value
        XCTAssertEqual(firstStatus, .connected(macName: "Studio Mac"))
        XCTAssertEqual(voiceFirst.macForward.pairingStatus, .connected(macName: "Studio Mac"))
        let saved = try XCTUnwrap(MacForwardStore.load(in: storageFirst))
        XCTAssertEqual(saved.endpoint.mcpURL.absoluteString, "http://192.168.1.103:47210/mcp")
        XCTAssertEqual(saved.token, mintedFixture)
        XCTAssertEqual(saved.label, "Studio Mac")
        XCTAssertFalse(isolated.defaults.dictionaryRepresentation().description.contains(mintedFixture))

        let voiceSecond = TestAppFactory.makeVoice(transport: transport, storage: storageSecond)

        let secondStatus = await voiceSecond.handleMacPairingLink(pairingURL, autoDismissAfter: nil)?.value
        XCTAssertEqual(secondStatus, .failed(.codeAlreadyUsed))
        XCTAssertEqual(voiceSecond.macForward.pairingStatus, .failed(.codeAlreadyUsed))
        XCTAssertNil(MacForwardStore.load(in: storageSecond), "Reused pairing code must never save a MacForwardConfig")
        XCTAssertNil(try? Keychain.read("macForward.bearerToken", storage: storageSecond), "Reused pairing code must never save a token in Keychain")

        let failureModes: [(mode: String, expected: MacForwardPairingFailure)] = [
            ("expired", .codeExpired),
            ("invalid", .codeInvalid),
            ("rate_limited", .rateLimited),
            ("unreachable", .unreachable(host: "192.168.1.103:47210")),
            ("redirect", .redirectBlocked(host: "192.168.1.103:47210")),
        ]
        for entry in failureModes {
            lock.withLock { mode = entry.mode }
            let outcome = await voiceSecond.handleMacPairingLink(pairingURL, autoDismissAfter: nil)?.value
            XCTAssertEqual(outcome, .failed(entry.expected), entry.mode)
            XCTAssertNil(MacForwardStore.load(in: storageSecond), entry.mode)
            XCTAssertNil(try? Keychain.read("macForward.bearerToken", storage: storageSecond), entry.mode)
        }

        let logs = AppLog.shared.lines.drop(while: { !$0.hasSuffix(marker) }).joined(separator: "\n")
        XCTAssertFalse(logs.contains(pairingCode), "Pairing code must never appear in AppLog")
        XCTAssertFalse(logs.contains(mintedFixture), "Bearer token must never appear in AppLog")
    }

    func testMacPairingFeedbackCopyFollowsPokiLanguage() {
        let saved = AppLocalization.shared.preference
        defer { AppLocalization.shared.preference = saved }

        let cases: [(
            language: String,
            connected: String,
            connecting: String,
            failureTitle: String,
            alreadyUsed: String,
            expired: String,
            unreachable: String,
            missingURL: String,
            invalidURL: String,
            missingCode: String
        )] = [
            (
                "en",
                "Connected to Studio Mac",
                "Connecting to Studio Mac…",
                "Could Not Connect to Mac",
                "This pairing code has already been used. Create a new code on your Mac.",
                "This pairing code has expired. Create a new code on your Mac.",
                "Could not connect to Mac at 192.168.1.103:47210. Make sure Poki CLI is running on the same network.",
                "This pairing link is missing the Mac address.",
                "This pairing link has an invalid Mac address.",
                "This pairing link is missing the pairing code."
            ),
            (
                "vi",
                "Đã kết nối với Studio Mac",
                "Đang kết nối với Studio Mac…",
                "Không thể kết nối với Mac",
                "Mã ghép nối này đã được sử dụng. Hãy tạo mã mới trên Mac.",
                "Mã ghép nối này đã hết hạn. Hãy tạo mã mới trên Mac.",
                "Không thể kết nối với Mac tại 192.168.1.103:47210. Đảm bảo Poki CLI đang chạy trên cùng mạng.",
                "Liên kết ghép nối này thiếu địa chỉ Mac.",
                "Liên kết ghép nối này có địa chỉ Mac không hợp lệ.",
                "Liên kết ghép nối này thiếu mã ghép nối."
            ),
        ]

        for expected in cases {
            AppLocalization.shared.preference = expected.language
            XCTAssertEqual(MacForwardPairingCopy.connectedMessage(macName: "Studio Mac"), expected.connected, expected.language)
            XCTAssertEqual(MacForwardPairingCopy.connectingMessage(macName: "Studio Mac"), expected.connecting, expected.language)
            XCTAssertEqual(MacForwardPairingCopy.failureTitle(), expected.failureTitle, expected.language)
            XCTAssertEqual(MacForwardPairingCopy.failureReason(.codeAlreadyUsed), expected.alreadyUsed, expected.language)
            XCTAssertEqual(MacForwardPairingCopy.failureReason(.codeExpired), expected.expired, expected.language)
            XCTAssertEqual(MacForwardPairingCopy.failureReason(.unreachable(host: "192.168.1.103:47210")), expected.unreachable, expected.language)
            XCTAssertEqual(MacForwardPairingCopy.failureReason(.link(.missingURL)), expected.missingURL, expected.language)
            XCTAssertEqual(MacForwardPairingCopy.failureReason(.link(.invalidURL)), expected.invalidURL, expected.language)
            XCTAssertEqual(MacForwardPairingCopy.failureReason(.link(.missingCode)), expected.missingCode, expected.language)
        }
    }
}
