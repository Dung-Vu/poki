import XCTest
@testable import Poki

@MainActor
final class AgyBridgeLinkTests: XCTestCase {
    private var storage: PokiStorage!
    private var suiteName: String!

    override func setUp() {
        suiteName = "poki.test.agybridge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        storage = PokiStorage(defaults: defaults, keychainService: "poki.test.\(UUID().uuidString)")
    }

    override func tearDown() {
        if let saved = CustomProviders.provider(AgyBridgeLink.providerID, storage: storage) {
            CustomProviders.remove(saved.id, storage: storage)
        }
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        storage = nil
    }

    func testParsesLocalAndTailscaleLink() throws {
        let raw = "poki://agy-bridge?url=http%3A%2F%2Fmy-mac.local%3A8792%2Fv1&backup=http%3A%2F%2F100.100.20.30%3A8792%2Fv1&model=gemini-4-hydrogen-low&token=0123456789abcdef0123456789abcdef"
        let link = try XCTUnwrap(AgyBridgeLink(url: try XCTUnwrap(URL(string: raw))))
        XCTAssertEqual(link.name, "AGY Bridge")
        XCTAssertEqual(link.primaryURL, "http://my-mac.local:8792/v1")
        XCTAssertEqual(link.backupURLs, ["http://100.100.20.30:8792/v1"])
        XCTAssertEqual(link.model, "gemini-4-hydrogen-low")
        XCTAssertEqual(link.hostSummary, "my-mac.local (100.100.20.30)")
        XCTAssertFalse(link.hostSummary.contains(link.token))
    }

    func testRejectsPublicPlainHTTPAndShortTokens() throws {
        let badURLs = [
            "poki://agy-bridge?url=http%3A%2F%2Fexample.com%3A8792%2Fv1&token=0123456789abcdef0123456789abcdef",
            "poki://agy-bridge?url=http%3A%2F%2Fmy-mac.local%3A8792%2Fv1&token=short",
            "poki://agy-bridge?url=https%3A%2F%2Fuser:pass@bridge.example.com%2Fv1&token=0123456789abcdef",
            "poki://agy-bridge?url=http%3A%2F%2Fmy-mac.local%3A8792%2Fv1&model=..%2Fbad&token=0123456789abcdef",
        ]
        for raw in badURLs {
            XCTAssertNil(AgyBridgeLink(url: try XCTUnwrap(URL(string: raw))), raw)
        }
    }

    func testApplySavesProviderKeychainAndSelectsActiveChatModel() throws {
        let token1 = "aaaa1111bbbb2222cccc3333"
        let raw1 = "poki://agy-bridge?url=http%3A%2F%2Fmy-mac.local%3A8792%2Fv1&backup=http%3A%2F%2F100.100.20.30%3A8792%2Fv1&token=\(token1)"
        let link1 = try XCTUnwrap(AgyBridgeLink(url: try XCTUnwrap(URL(string: raw1))))
        let saved1 = try AgyBridgeLink.apply(link1, storage: storage)

        XCTAssertEqual(saved1.id, AgyBridgeLink.providerID)
        XCTAssertEqual(saved1.endpoints.map(\.normalized), ["http://my-mac.local:8792/v1", "http://100.100.20.30:8792/v1"])
        XCTAssertEqual(saved1.endpoints.map(\.api), [.chatCompletions, .chatCompletions])
        XCTAssertEqual(CustomProviders.key(saved1.id, storage: storage), token1)
        XCTAssertEqual(ModelKeys.selectedProvider(in: storage), .custom)
        XCTAssertEqual(ModelKeys.selectedModel(in: storage), CustomProviders.choiceID(saved1.id, "gemini-4-hydrogen-low"))

        // Re-applying updates in place without duplicating the provider.
        let token2 = "dddd4444eeee5555ffff6666"
        let raw2 = "poki://agy-bridge?url=http%3A%2F%2F192.168.1.50%3A8792%2Fv1&model=gemini-4-carbon-low&token=\(token2)"
        let link2 = try XCTUnwrap(AgyBridgeLink(url: try XCTUnwrap(URL(string: raw2))))
        let saved2 = try AgyBridgeLink.apply(link2, storage: storage)

        XCTAssertEqual(saved2.id, saved1.id)
        XCTAssertEqual(CustomProviders.all(in: storage).count, 1)
        XCTAssertEqual(CustomProviders.key(saved2.id, storage: storage), token2)
        XCTAssertEqual(ModelKeys.selectedModel(in: storage), CustomProviders.choiceID(saved2.id, "gemini-4-carbon-low"))
    }

    func testCustomEndpointDeadlineAllowsAgyBridgeLatency() {
        XCTAssertEqual(ConnectionCheck.deadline(for: .custom), 30)
        XCTAssertEqual(ConnectionCheck.deadline(for: .gemini), 10)
    }

    func testBridgeModelFamiliesStartTickedForChat() {
        for id in ["gemini-helium-medium", "gemini-4-hydrogen-low", "gemini-4-carbon-low"] {
            XCTAssertTrue(ModelCatalog.recommended(id), id)
        }
    }

    func testPreferredDiscoveredModelAndDiscoveryErrorMapping() {
        XCTAssertEqual(
            CustomProviders.preferredDiscoveredModel(from: ["gemini-4-neon-high", "gemini-4-hydrogen-low", "gemini-helium-medium"]),
            "gemini-helium-medium"
        )
        XCTAssertEqual(CustomProviders.preferredDiscoveredModel(from: ["custom-model-a"]), "custom-model-a")
        XCTAssertNil(CustomProviders.preferredDiscoveredModel(from: []))
        XCTAssertEqual(CustomProviders.connectionResult(for: .authentication), .badKey(reason: nil))
        XCTAssertEqual(CustomProviders.connectionResult(for: .unsupported), .noEndpoint)
        XCTAssertEqual(
            CustomProviders.connectionResult(for: .transport(.reachability)),
            .customTransport(.reachability)
        )
    }
}
