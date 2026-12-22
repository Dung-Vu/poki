import Foundation
import os
import PiSwiftAI
import XCTest
@testable import Poki

/// The owner's voice request right after the USB cable came out: the Mac's name still pointed at the
/// cable, so every sentence hung until the next one replaced it.
final class AddressRaceTests: XCTestCase {
    private let suite = "AddressRaceTests"
    private let mac = "http://Mac.local:8792/v1"
    private let tailscale = "http://100.64.0.7:8792/v1"
    private let lan = "http://192.168.1.9:8792/v1"

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    /// Hosts that answer, with the address they answer at; any other host hangs, as a dead address does.
    private func race(_ answers: [String: String], wifi: [String: String] = [:]) -> AddressRace {
        AddressRace(connect: { host, _, wifiOnly in
            if let ip = (wifiOnly ? wifi : answers)[host] { return AddressRace.Opened(ip: ip) }
            try? await Task.sleep(for: .seconds(60))
            return nil
        }, stagger: .milliseconds(20), limit: .milliseconds(500), remembered: LastAddresses(suite: suite))
    }

    private func send(_ race: AddressRace, backups: [String], _ transport: Recorder) async throws -> CustomEndpointClient {
        let client = CustomEndpointClient(inner: transport, primary: mac, backups: backups, race: race)
        _ = try await client.send(URLRequest(url: URL(string: mac + "/chat/completions")!))
        return client
    }

    func testAHungNameGoesStraightToTheBackupThatAnswers() async throws {
        let transport = Recorder()
        let started = ContinuousClock.now
        _ = try await send(race(["192.168.1.9": "192.168.1.9"]), backups: [tailscale, lan], transport)
        XCTAssertEqual(transport.hosts, ["192.168.1.9"], "The dead addresses get no request")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    func testAStaleNameIsFoundOverWiFiAndRemembered() async throws {
        let transport = Recorder()
        _ = try await send(race([:], wifi: ["Mac.local": "192.168.0.102"]), backups: [tailscale], transport)
        // The name gives nothing at all now: the address it last had still works.
        _ = try await send(race(["192.168.0.102": "192.168.0.102"]), backups: [tailscale], transport)
        XCTAssertEqual(transport.hosts, ["192.168.0.102", "192.168.0.102"])
    }

    func testTheCablesOwnAddressIsUsedButNotRemembered() async throws {
        let transport = Recorder()
        _ = try await send(race(["Mac.local": "169.254.29.36"]), backups: [], transport)
        XCTAssertEqual(transport.hosts, ["169.254.29.36"])
        XCTAssertNil(LastAddresses(suite: suite)["Mac.local"])
    }

    func testTheFirstAddressStaysPreferredWhenAllAnswer() async throws {
        let transport = Recorder()
        _ = try await send(race(["Mac.local": "192.168.0.102", "100.64.0.7": "100.64.0.7"]), backups: [tailscale], transport)
        XCTAssertEqual(transport.hosts, ["192.168.0.102"])
    }

    func testNoAnswerIsToldSoonAndNotTriedAgain() async throws {
        let transport = Recorder()
        let client = CustomEndpointClient(inner: transport, primary: mac, backups: [tailscale], race: race([:]))
        do {
            _ = try await client.send(URLRequest(url: URL(string: mac + "/chat/completions")!))
            XCTFail("No address answered")
        } catch {
            XCTAssertTrue(error is CustomEndpointClient.NoAddressAnswered, "\(error)")
            XCTAssertFalse(isRetryableProviderError(error))
        }
        XCTAssertEqual(transport.hosts, [])
        XCTAssertEqual(client.seen?.transportIssue, .noAddressAnswered)
    }

    func testPublicAddressesAreNotRaced() {
        XCTAssertFalse(AddressRace.applies(to: ["https://a.example/v1", "https://b.example/v1"].compactMap(URL.init)))
        XCTAssertFalse(AddressRace.applies(to: ["http://mac.example.ts.net:11434/v1"].compactMap(URL.init)))
        XCTAssertTrue(AddressRace.applies(to: [mac].compactMap(URL.init)))
    }

    /// Real sockets, through the client as the app makes it: the first address drops every packet.
    func testARealDeadAddressDoesNotHoldUpTheRequest() async throws {
        let server = try FakeCompletions(replies: [FakeCompletions.text("OK")])
        let dead = "http://192.0.2.1:8792/v1"
        let client = CustomEndpointClient(primary: dead, backups: ["http://127.0.0.1:\(server.port)/v1"])
        let request = try TestJSON.makePOSTRequest(dead + "/chat/completions", headers: ["Content-Type": "application/json"],
                                                   json: ["model": "fixture", "stream": true])
        let started = ContinuousClock.now
        let response = try await client.send(request)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))
        XCTAssertEqual(server.requests.count, 1)
    }

    func testARefusedPortEndsBeforeTheLimit() async {
        let started = ContinuousClock.now
        let found = await AddressRace(limit: .seconds(30), remembered: LastAddresses(suite: suite))
            .first(of: ["http://127.0.0.1:1/v1", "http://127.0.0.1:2/v1"].compactMap(URL.init))
        XCTAssertNil(found)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(15))
    }
}

private final class Recorder: ProviderHTTPClient {
    private let sent = OSAllocatedUnfairLock(initialState: [String]())
    var hosts: [String] { sent.withLock { $0 } }
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        sent.withLock { $0.append(request.url?.host ?? "?") }
        return ProviderHTTPResponse(statusCode: 200, body: Data())
    }
}
