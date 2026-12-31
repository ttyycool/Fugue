import AppKit
import CoreImage
import XCTest
@testable import FugueServerSettingsKit

/// Settings › Remote Hosts without a server: which of a relay's tunnels are machines to list, the
/// saved host that already reaches one, the routes the dialog offers to it, and pairing QR codes
/// read from images.
final class RelayDirectoryTests: XCTestCase {
    private func node(_ tunnel: String, name: String? = nil, os: String = "linux", capabilities: [String]? = nil,
                      directUrls: [String] = [], authRequired: Bool = true) -> RelayNodeDTO {
        RelayNodeDTO(tunnelId: tunnel, name: name ?? tunnel, os: os, arch: "arm64", serverVersion: "0.3.0", relayPath: "/t/\(tunnel)",
                     directUrls: directUrls, authRequired: authRequired, capabilities: capabilities, connectedAt: 1_700_000_000)
    }

    private func host(_ name: String, _ address: String) -> RemoteHostDTO {
        RemoteHostDTO(id: UUID().uuidString, name: name, address: address, kind: "http")
    }

    func testServersAreChosenByCapabilitiesThenByOSAndThisMachineIsHidden() {
        let nodes = [
            node("lin-server01", capabilities: ["server", "web_terminal"]),
            // Names its capabilities and is no server: hidden even with a known OS.
            node("mac-webonly1", os: "macos", capabilities: ["web_terminal"]),
            // Old nodes name no capabilities: a known OS means a server ...
            node("win-oldsrv01", os: "windows", capabilities: nil),
            node("lin-emptycap", capabilities: []),
            // ... and `unknown` a web-only tunnel (an app's own Web Shell tunnel).
            node("app-tunnel01", os: "unknown", capabilities: nil),
            // A server whose OS the relay did not get still counts by its capabilities.
            node("odd-server01", os: "unknown", capabilities: ["server"]),
            node("mac-thismac1", os: "macos", capabilities: ["server"]),
        ]
        XCTAssertEqual(RelayNodeDTO.servers(nodes, ownTunnelID: "mac-thismac1").map(\.tunnelId),
                       ["lin-server01", "win-oldsrv01", "lin-emptycap", "odd-server01"])
        XCTAssertTrue(RelayNodeDTO.servers(nodes, ownTunnelID: nil).map(\.tunnelId).contains("mac-thismac1"))
        XCTAssertTrue(RelayNodeDTO.servers(nodes, ownTunnelID: "  ").map(\.tunnelId).contains("mac-thismac1"))
    }

    func testARelaysListDecodesWithCapabilitiesAndFromOlderRelaysWithout() throws {
        let json = """
        {"ok": true, "nodes": [
          {"tunnelId": "lin-0123456789ab", "name": "devbox", "os": "linux", "arch": "x86_64", "serverVersion": "0.3.0",
           "relayPath": "/t/lin-0123456789ab", "directUrls": ["http://10.0.0.5:17777"], "authRequired": true,
           "capabilities": ["server", "web_terminal"], "connectedAt": 1700000000},
          {"tunnelId": "mac-0123456789ab", "name": "old", "os": "macos", "relayPath": "/t/mac-0123456789ab",
           "directUrls": [], "authRequired": false}
        ]}
        """
        struct Response: Decodable { var nodes: [RelayNodeDTO] }
        let nodes = try JSONDecoder().decode(Response.self, from: Data(json.utf8)).nodes
        XCTAssertEqual(nodes[0].capabilities, ["server", "web_terminal"])
        XCTAssertNil(nodes[1].capabilities)
        XCTAssertFalse(nodes[1].authRequired)
        XCTAssertEqual(nodes[0].relayConnectURL(relayBaseURL: "http://relay:8765/"), "http://relay:8765/t/lin-0123456789ab")
    }

    @MainActor
    func testAMachineFindsItsSavedHostAndOffersItsRoutes() {
        let devbox = node("lin-0123456789ab", name: "devbox", directUrls: ["http://10.0.0.5:17777"])
        let viaRelay = host("box", "http://relay:8765/t/lin-0123456789ab")
        let direct = host("box", "http://10.0.0.5:17777")
        let other = host("x", "http://relay:8765/t/lin-ffffffffffff")
        XCTAssertEqual(devbox.savedHost(relayBaseURL: "http://relay:8765", among: [other, viaRelay])?.id, viaRelay.id)
        XCTAssertEqual(devbox.savedHost(relayBaseURL: "http://relay:8765", among: [direct])?.id, direct.id)
        XCTAssertNil(devbox.savedHost(relayBaseURL: "http://relay:8765", among: [other]))
        // Saved through another relay, or written another way: still the same machine.
        XCTAssertNotNil(devbox.savedHost(relayBaseURL: "http://relay:8765", among: [host("box", "https://elsewhere.example.com/t/LIN-0123456789AB")]))
        XCTAssertNotNil(devbox.savedHost(relayBaseURL: "http://relay:8765", among: [host("box", "HTTP://10.0.0.5:17777/")]))

        let choices = HostEditorModel.choices(for: devbox, relayBaseURL: "http://relay:8765")
        XCTAssertEqual(choices.map(\.address), ["http://relay:8765/t/lin-0123456789ab", "http://10.0.0.5:17777"])
        XCTAssertEqual(HostEditorModel.choices(for: node("lin-only-relay1"), relayBaseURL: "http://r:1").count, 1)
    }

    /// A QR code made the way a phone screenshot or an exported image would hold one.
    private func generatedQR(_ text: String, transparentBackground: Bool = false) throws -> CGImage {
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        var image = try XCTUnwrap(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        if transparentBackground {
            // Black modules on nothing: white turned to alpha 0.
            let mask = try XCTUnwrap(CIFilter(name: "CIMaskToAlpha"))
            mask.setValue(image.applyingFilter("CIColorInvert"), forKey: kCIInputImageKey)
            let alpha = try XCTUnwrap(mask.outputImage)
            image = CIImage(color: .black).cropped(to: image.extent)
                .applyingFilter("CIBlendWithAlphaMask", parameters: [
                    kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: image.extent),
                    kCIInputMaskImageKey: alpha,
                ])
        }
        return try XCTUnwrap(CIContext().createCGImage(image, from: image.extent))
    }

    func testQRCodesAreReadFromImagesFilesAndThePasteboard() throws {
        let link = "http://192.0.2.22:8765/t/lin-0123456789ab/mobile?token=abc123"
        XCTAssertEqual(ServerSettingsQRCode.decode(try generatedQR(link)), [link])
        XCTAssertEqual(ServerSettingsQRCode.decode(try generatedQR(link, transparentBackground: true)), [link], "transparent PNG export")

        // This Mac's own card draws its code with the same generator.
        let shown = try XCTUnwrap(ServerSettingsQRCode.image(for: link, scale: 4))
        XCTAssertEqual(ServerSettingsQRCode.decode(shown), [link])

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-qr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("pairing.png")
        let rep = NSBitmapImageRep(cgImage: try generatedQR(link))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
        XCTAssertEqual(ServerSettingsQRCode.decode(try XCTUnwrap(NSImage(contentsOf: file))), [link], "an image file chosen in the dialog")

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("fugue-qr-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("not an image", forType: .string)
        XCTAssertNil(ServerSettingsQRCode.decode(pasteboard: pasteboard), "no image on the clipboard")
        pasteboard.clearContents()
        pasteboard.writeObjects([NSImage(cgImage: try generatedQR(link), size: .zero)])
        XCTAssertEqual(ServerSettingsQRCode.decode(pasteboard: pasteboard), [link])
        pasteboard.clearContents()
        pasteboard.writeObjects([file as NSURL])
        XCTAssertEqual(ServerSettingsQRCode.decode(pasteboard: pasteboard), [link], "a copied image file")

        let blank = try XCTUnwrap(CIContext().createCGImage(
            CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64)),
            from: CGRect(x: 0, y: 0, width: 64, height: 64)))
        XCTAssertEqual(ServerSettingsQRCode.decode(blank), [])
    }

    func testARelayOnThisNetworkIsAskedWithoutTheSystemsProxy() {
        for host in ["localhost", "127.0.0.1", "::1", "studio.local", "10.0.0.5", "192.168.1.20", "172.16.0.1", "172.31.255.1", "100.64.0.1", "100.127.3.4"] {
            XCTAssertTrue(RelayAddress.isDirectLANHost(host), host)
        }
        for host in ["relay.example.com", "172.15.0.1", "172.32.0.1", "100.63.0.1", "100.128.0.1", "8.8.8.8", "11.0.0.1"] {
            XCTAssertFalse(RelayAddress.isDirectLANHost(host), host)
        }
    }

    // MARK: The relay's settings

    func testTheRelaysDraftsAreSentCleanAndCommandLineOverridesAreLeftAlone() throws {
        func patch(_ enabled: Bool, _ url: String, _ token: String, _ name: String?, overridden: Set<String> = []) -> Result<[String: Any], RelayPatch.Invalid> {
            RelayPatch.make(enabled: enabled, url: url, token: token, nodeName: name, overridden: overridden.contains)
        }
        if case .success = patch(true, "relay example", "", nil) { XCTFail("an invalid address is not sent") }
        switch patch(true, " https://relay.example.com/ ", "with space", nil) {
        case .success: XCTFail("a token with a space is not sent")
        case .failure(let invalid): XCTAssertEqual(invalid.message, "The relay access token cannot contain spaces or non-ASCII characters.")
        }
        if case .success = patch(true, "", "", nil) { XCTFail("a relay that is on needs its address") }

        let sent = try patch(true, " https://relay.example.com/ ", " relaytok ", " build-box ").get()
        XCTAssertEqual(sent["relay_enabled"] as? Bool, true)
        XCTAssertEqual(sent["relay_url"] as? String, "https://relay.example.com")
        XCTAssertEqual(sent["relay_auth_token"] as? String, "relaytok")
        XCTAssertEqual(sent["node_name"] as? String, "build-box")
        XCTAssertNil(try patch(true, "relay.example.com", "", nil).get()["node_name"], "a name that was not edited is not sent")

        // Turning the relay off with the address cleared clears it in the server too.
        let off = try patch(false, "", "", nil).get()
        XCTAssertEqual(off["relay_url"] as? String, "")
        XCTAssertEqual(off["relay_enabled"] as? Bool, false)

        // `--relay` / `--node-name` for this run: those fields are not sent.
        let pinned = try patch(true, "relay.example.com", "new", "x", overridden: ["relay_url", "node_name"]).get()
        XCTAssertEqual(Set(pinned.keys), ["relay_auth_token"])
    }

    private func reply(enabled: Bool = true, state: String, publicURL: String? = nil, error: String? = nil) throws -> ServerConfigReplyDTO {
        let config = #"{"http_port": 0, "allow_lan": false, "auth_token": "srvtok", "relay_enabled": \#(enabled), "relay_url": "relay:8765", "relay_auth_token": "relaytok", "tunnel_id": "", "node_name": "studio"}"#
        func quoted(_ text: String?) -> String { text.map { "\"\($0)\"" } ?? "null" }
        let json = #"{"config": \#(config), "effective": \#(config), "overridden": [], "relay": {"state": "\#(state)", "public_url": \#(quoted(publicURL)), "tunnel_id": null, "error": \#(quoted(error))}}"#
        return try JSONDecoder().decode(ServerConfigReplyDTO.self, from: Data(json.utf8))
    }

    func testTheRelaysStateExplainsARefusedToken() throws {
        let error = "relay refused the tunnel (unauthorized): missing or invalid relay token"
        let refused = RelayStatusLine.make(try reply(state: "reconnecting", error: error))
        XCTAssertTrue(refused.bad)
        XCTAssertTrue(refused.text.contains("access token"), refused.text)
        let off = RelayStatusLine.make(try reply(enabled: false, state: "reconnecting", error: error))
        XCTAssertFalse(off.bad)
        XCTAssertEqual(off.text, "Not connected to a relay")
        let good = RelayStatusLine.make(try reply(state: "connected", publicURL: "http://relay:8765/t/x"))
        XCTAssertFalse(good.bad)
        XCTAssertEqual(good.text, "Connected · http://relay:8765/t/x")
        let pending = RelayStatusLine.make(try reply(state: "connecting"))
        XCTAssertFalse(pending.bad)
        XCTAssertEqual(pending.text, "Connecting to the relay…")
    }
}
