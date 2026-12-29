import AppKit
import XCTest
@testable import Fugue

/// The mobile pairing QR code must carry an address a phone can open: the relay, or this Mac on
/// the LAN; never the server's loopback listener (`mobile_url` is `http://127.0.0.1:…`).
final class MobilePairingTests: XCTestCase {
    private func info(_ json: String) throws -> ServerInfoDTO {
        try JSONDecoder().decode(ServerInfoDTO.self, from: Data(json.utf8))
    }

    private func base(_ extra: String) -> String {
        """
        {"protocol":1,"server_pid":1,"version":"0.1.0","uptime_seconds":5,"state_dir":"/tmp/fugue-test",
         "session_count":0,"window_count":0,"block_count":0,"feishu_enabled":false,"feishu_state":"disabled",
         "feishu_bindings":0\(extra)}
        """
    }

    /// The live server of 2026-12-07: loopback listener, relay connected, no `mobile_pairing`
    /// yet (a server older than this change). The QR code must be the relay's address.
    func testOlderServerWithAConnectedRelayPairsThroughTheRelay() throws {
        let i = try info(base("""
        ,"http_base_url":"http://127.0.0.1:60077","mobile_url":"http://127.0.0.1:60077/mobile?token=c890",
        "relay_state":"connected","relay_url":"http://192.0.2.22:8765/t/mac-0a1b2c3d4e5f"
        """))
        let pairing = MobilePairing.resolve(i, lanAddress: { XCTFail("no LAN lookup needed"); return nil })
        XCTAssertEqual(pairing, .reachable(url: "http://192.0.2.22:8765/t/mac-0a1b2c3d4e5f/mobile?token=c890", via: .relay))
        XCTAssertFalse(pairing.url!.contains("127.0.0.1"))
    }

    func testServerProvidedPairingWins() throws {
        let i = try info(base("""
        ,"mobile_url":"http://127.0.0.1:1/mobile?token=t","relay_state":"connected","relay_url":"http://relay/t/x",
        "mobile_pairing":{"url":"http://192.168.1.9:17777/mobile?token=t","via":"lan","reason":null,"relay_state":"connected"}
        """))
        XCTAssertEqual(MobilePairing.resolve(i), .reachable(url: "http://192.168.1.9:17777/mobile?token=t", via: .lan))

        let none = try info(base("""
        ,"mobile_url":"http://127.0.0.1:1/mobile?token=t","relay_state":"reconnecting",
        "mobile_pairing":{"url":null,"via":"none","reason":"loopback_only","relay_state":"reconnecting"}
        """))
        XCTAssertEqual(MobilePairing.resolve(none), .unreachable(.loopbackOnly(relayState: "reconnecting")))
        let noLAN = try info(base(#","mobile_pairing":{"url":null,"via":"none","reason":"no_lan_address","relay_state":"disconnected"}"#))
        XCTAssertEqual(MobilePairing.resolve(noLAN), .unreachable(.noLANAddress))
    }

    /// The Mac default without a relay: nothing to scan, and the menu says why and offers LAN access.
    func testLoopbackOnlyServerExplainsInsteadOfShowingALoopbackQRCode() throws {
        let i = try info(base(#","mobile_url":"http://127.0.0.1:60077/mobile?token=t","relay_state":"disconnected""#))
        let pairing = MobilePairing.resolve(i, lanAddress: { "192.168.1.5" })
        XCTAssertEqual(pairing, .unreachable(.loopbackOnly(relayState: nil)))
        XCTAssertNil(pairing.url)
        XCTAssertTrue(pairing.offersLANAccess)
        XCTAssertTrue(pairing.caption.contains("127.0.0.1"))

        let connecting = try info(base(#","mobile_url":"http://127.0.0.1:60077/mobile","relay_state":"connecting","relay_url":"http://r/t/x""#))
        XCTAssertEqual(MobilePairing.resolve(connecting), .unreachable(.loopbackOnly(relayState: "connecting")))
    }

    func testOlderServerListeningOnEveryInterfaceUsesThisMacsLANAddress() throws {
        let i = try info(base(#","mobile_url":"http://0.0.0.0:17777/mobile?token=t","relay_state":"disconnected""#))
        XCTAssertEqual(MobilePairing.resolve(i, lanAddress: { "192.168.1.5" }),
                       .reachable(url: "http://192.168.1.5:17777/mobile?token=t", via: .lan))
        XCTAssertEqual(MobilePairing.resolve(i, lanAddress: { nil }), .unreachable(.noLANAddress))
        let none = try info(base(""))
        XCTAssertEqual(MobilePairing.resolve(none), .unreachable(.noListener))
    }
}
