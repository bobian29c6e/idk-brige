import XCTest
@testable import AIClockBridge

final class DeviceMoveTests: XCTestCase {
    private let suite = "DeviceMove.\(UUID().uuidString)"
    private let previous = DeviceClient.preferences
    private let previousPoll = DeviceClient.devicePollAt
    private let previousPresence = DeviceClient.presence
    private let old = "192.168.31.168"
    private let id = "001122334455"
    private let oldBridge = "192.168.31.190:8765"

    override func setUp() {
        DeviceClient.preferences = UserDefaults(suiteName: suite)!
        DeviceClient.presence = DevicePresence()
        DeviceClient.selectManually(old)
        seed(id)
    }

    private func seed(_ identity: String) {
        let key = "paired_bridge.\(old):80"
        DeviceClient.preferences.set(oldBridge, forKey: key)
        DeviceClient.preferences.set(identity, forKey: "identity." + key)
    }

    override func tearDown() {
        DeviceClient.preferences.removePersistentDomain(forName: suite)
        DeviceClient.preferences = previous
        DeviceClient.devicePollAt = previousPoll
        DeviceClient.presence = previousPresence
    }

    func testDiscoveryLimitedToPrivateAddresses() {
        for ip in ["127.0.0.1", "169.254.2.3", "172.32.1.1", "192.0.2.1", "bad"] {
            XCTAssertFalse(DeviceClient.isPrivateLAN(ip))
        }
        for ip in ["10.0.1.2", "172.16.1.1", "172.31.255.1", "192.168.1.102"] {
            XCTAssertTrue(DeviceClient.isPrivateLAN(ip))
        }
    }

    func testPassiveMoveFollowsSameBoardOnly() {
        let target = URL(string: "http://127.0.0.1")!
        let other = "112233445566"
        DeviceClient.acceptMovedBoard(target: target, id: other, prior: "paired_bridge.\(old):80")
        XCTAssertEqual(DeviceClient.host, old)
        _ = DeviceClient.presence.observe(ip: "127.0.0.1", at: Date())
        DeviceClient.presence.confirm(ip: "127.0.0.1")
        DeviceClient.acceptMovedBoard(target: target, id: id, prior: "paired_bridge.\(old):80")
        XCTAssertEqual(DeviceClient.host, "127.0.0.1")
        XCTAssertEqual(DeviceClient.lastSeenIP, "127.0.0.1")
        XCTAssertTrue(DeviceClient.isManuallySelected)
        DeviceClient.observePoll(path: "/snapshot", ip: "192.168.1.9")
        XCTAssertEqual(DeviceClient.host, "127.0.0.1")
    }

    func testStaleDiscoveryCannotOverrideNewSelectionOrCustomEndpoint() {
        let target = URL(string: "http://192.168.1.103")!
        for address in ["192.168.1.9", "http://\(old):8080"] {
            DeviceClient.selectManually(address)
            DeviceClient.acceptMovedBoard(target: target, id: id, prior: "paired_bridge.\(old):80")
            XCTAssertEqual(DeviceClient.host, address)
        }
    }

    func testDiscoveryRejectsOtherBoardsAndWrongReportedIP() {
        XCTAssertFalse(DeviceClient.matchesDiscovery(Data(), ip: old, id: id))
        let offline = Data(#"{"mode":"codex","sprite_rev":1,"ip":"\#(old)","device_id":"\#(id)","wifi_connected":false}"#.utf8)
        XCTAssertFalse(DeviceClient.matchesDiscovery(offline, ip: old, id: id))
        let legacy = Data(#"{"mode":"codex","sprite_rev":1}"#.utf8)
        XCTAssertTrue(DeviceClient.matchesDiscovery(legacy, ip: old, id: nil))
        XCTAssertFalse(DeviceClient.matchesDiscovery(legacy, ip: old, id: id))
        let ip = "192.168.1.103"
        for (reported, board, expected) in [(ip,id,true), (old,id,false), (ip,"112233445566",false), (ip,"",false)] {
            let data = Data(#"{"mode":"codex","sprite_rev":1,"ip":"\#(reported)","device_id":"\#(board)"}"#.utf8)
            XCTAssertEqual(DeviceClient.matchesDiscovery(data, ip: ip, id: id), expected)
        }
    }
}

extension DeviceMoveTests {
    func testAutomaticModeKeepsPinnedBoardWhenAnotherVerifiedESPCalls() {
        DeviceClient.enableAutomaticSelection()
        let ip = "192.0.2.2"
        _ = DeviceClient.presence.observe(ip: ip, at: Date())
        DeviceClient.presence.confirm(ip: ip)
        for path in ["/snapshot", "/status"] {
            DeviceClient.observePoll(path: path, ip: ip)
            XCTAssertEqual(DeviceClient.host, old)
            XCTAssertEqual(DeviceClient.lastSeenIP, "")
        }
        XCTAssertEqual(DeviceClient.presence.devices.map(\.ip), [ip])
    }

    func testDiscoveryUsesActualNetworkAndRotatesBoundedPages() {
        let small = DeviceClient.subnetPage(local: "192.168.1.102", mask: inet_addr("255.255.255.192"), page: 0)
        XCTAssertEqual(small.ips.first, "192.168.1.65")
        XCTAssertEqual(small.ips.last, "192.168.1.126")
        XCTAssertEqual(small.ips.count, 61)
        XCTAssertFalse(small.ips.contains("192.168.1.102"))
        let wide = DeviceClient.subnetPage(local: "192.168.0.102", mask: inet_addr("255.255.254.0"), page: 0)
        XCTAssertTrue(wide.ips.contains("192.168.1.103"))
        XCTAssertEqual(wide.ips.count, 509)
        var page = 0
        var hosts = Set<String>()
        repeat {
            let part = DeviceClient.subnetPage(local: "192.168.3.102", mask: inet_addr("255.255.252.0"), page: page)
            XCTAssertLessThanOrEqual(part.ips.count, 512)
            hosts.formUnion(part.ips)
            page = part.next
        } while page != 0
        XCTAssertEqual(hosts.count, 1021)
        XCTAssertTrue(DeviceClient.subnetPage(local: old, mask: 0, page: 0).ips.isEmpty)
    }

    func testReusedAddressAndStaleReverseSelectionViaHTTP() throws {
        let port = UInt16.random(in: 35000...39999)
        let url = URL(string: "http://127.0.0.1:\(port)")!
        let key = "paired_bridge.127.0.0.1:\(port)"
        let prefs = DeviceClient.preferences
        let replacement = "112233445566"
        let server = HTTPServer(port: port, routes: ["/api/info": {
            Data(#"{"ip":"127.0.0.1","mode":"codex","sprite_rev":1,"device_id":"\#(replacement)","bridge":"192.168.1.104:8765"}"#.utf8)
        }])
        let ready = expectation(description: "loopback ready")
        try server.start { _ in ready.fulfill() }
        wait(for: [ready], timeout: 3)
        defer { withExtendedLifetime(server) {} }
        for n in [101,102,104] {
            let local = "192.168.1.\(n)"
            prefs.set(local + ":8765", forKey: key)
            prefs.set(id, forKey: "identity." + key)
            if n == 104 { DeviceClient.selectManually(url.absoluteString, userInitiated: true) }
            let done = expectation(description: "check \(n)")
            DeviceClient.checkPairing(target: url, port: 8765, online: n >= 103, local: local,
                                      route: { _ in local }) { done.fulfill() }
            if n == 101 { DeviceClient.selectManually(url.absoluteString) }
            wait(for: [done], timeout: 6)
            XCTAssertEqual(prefs.string(forKey: "identity." + key), n == 104 ? replacement : id)
        }
    }

    func testOnlineLegacyEmptyIdentityUpgrades() throws {
        let port = UInt16.random(in: 35000...39999)
        let key = "paired_bridge.127.0.0.1:\(port)"
        let url = URL(string: "http://127.0.0.1:\(port)")!
        let local = "192.168.1.105"
        let server = HTTPServer(port: port, routes: ["/api/info": {
            Data(#"{"ip":"127.0.0.1","mode":"codex","sprite_rev":1,"device_id":"112233445566","bridge":"192.168.1.105:8765"}"#.utf8)
        }])
        let ready = expectation(description: "loopback ready")
        try server.start { _ in ready.fulfill() }
        wait(for: [ready], timeout: 3)
        DeviceClient.selectManually(url.absoluteString)
        DeviceClient.preferences.set(local + ":8765", forKey: key)
        DeviceClient.preferences.set("", forKey: "identity." + key)
        let done = expectation(description: "learn ID")
        DeviceClient.checkPairing(target: url, port: 8765, online: true, local: local,
                                  route: { _ in local }) { done.fulfill() }
        wait(for: [done], timeout: 6)
        XCTAssertEqual(DeviceClient.preferences.string(forKey: "identity." + key), "112233445566")
        withExtendedLifetime(server) {}
    }
}

extension DeviceMoveTests {
    func testUnroutableOldAddressStartsDiscoveryUnlessUserIsRebinding() {
        var requests: [String] = []
        func tick() {
            DeviceClient.healPairingIfNeeded(port: 8765, route: { _ in nil }) { url, port in
                requests.append("\(url.host!):\(port)")
            }
        }
        tick()
        XCTAssertEqual(requests, ["\(old):8765"])
        DeviceClient.selectManually(old, userInitiated: true)
        tick()
        tick()
        DeviceClient.acceptMovedBoard(target: URL(string: "http://192.168.1.103")!, id: id,
                                      prior: "paired_bridge.\(old):80")
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(DeviceClient.host, old)
    }

    func testExplicitBridgeWriteCannotErasePinnedIdentity() throws {
        let port = UInt16.random(in: 35000...39999)
        let server = HTTPServer(port: port, routes: ["/api/info": {
            Data(#"{"ip":"127.0.0.1","mode":"codex","sprite_rev":1,"device_id":""}"#.utf8)
        }], postRoutes: ["/api/bridge": { _ in XCTFail("unidentified replacement"); return Data() }])
        let ready = expectation(description: "loopback ready")
        try server.start { _ in ready.fulfill() }
        wait(for: [ready], timeout: 3)
        let key = "identity.paired_bridge.127.0.0.1:\(port)"
        DeviceClient.preferences.set(id, forKey: key)
        DeviceClient.selectManually("127.0.0.1:\(port)", userInitiated: true)
        let done = expectation(description: "refuse")
        DeviceClient.setBridgeHost(oldBridge) { error in
            XCTAssertNotNil(error)
            done.fulfill()
        }
        wait(for: [done], timeout: 6)
        XCTAssertEqual(DeviceClient.preferences.string(forKey: key), id)
        withExtendedLifetime(server) {}
    }
}
