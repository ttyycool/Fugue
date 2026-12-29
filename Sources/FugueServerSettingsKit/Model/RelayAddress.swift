import AppKit
import CoreImage
import Foundation
import UniformTypeIdentifiers

/// A relay address as fugue-server accepts it (`parse_relay_endpoint`): `host[:port]` (port 8765
/// when left out) or `http(s)://host[:port][/prefix]` (`ws(s)://` reads as `http(s)://`). The
/// same rules as the Terminal app's Remote Hosts page.
public struct RelayAddress: Equatable, Sendable {
    public static let defaultPort = 8765

    /// What `server-config.json` keeps as `relay_url`.
    public let raw: String
    /// The relay's own pages: `http(s)://host:port[/prefix]`.
    public let baseURL: String
    /// `http://`: anyone on the path can read every link, token and keystroke.
    public let isCleartext: Bool

    public enum ParseError: LocalizedError, Equatable {
        case empty
        case invalid(String)
        case invalidPort(String)

        public var errorDescription: String? {
            switch self {
            case .empty:
                return SL("Enter the relay's address, such as relay.example.com:8765 or https://relay.example.com.")
            case .invalid(let raw):
                return SL(format: "“%@” is not a relay address. Use host:port or http(s)://host[:port].", raw)
            case .invalidPort(let raw):
                return SL(format: "“%@” has an invalid port. Ports are 1 to 65535.", raw)
            }
        }
    }

    public static func parse(_ input: String) -> Result<RelayAddress, ParseError> {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard !trimmed.contains(where: { $0.isWhitespace }) else { return .failure(.invalid(trimmed)) }
        let lower = trimmed.lowercased()
        let schemes: [(prefix: String, scheme: String)] = [
            ("http://", "http"), ("https://", "https"), ("ws://", "http"), ("wss://", "https"),
        ]
        if let match = schemes.first(where: { lower.hasPrefix($0.prefix) }) {
            let normalized = "\(match.scheme)://\(trimmed.dropFirst(match.prefix.count))"
            guard let comps = URLComponents(string: normalized), let host = comps.host, !host.isEmpty,
                  comps.query == nil, comps.fragment == nil, comps.user == nil else {
                return .failure(.invalid(trimmed))
            }
            if let port = comps.port, !(1...65535).contains(port) { return .failure(.invalidPort(trimmed)) }
            return .success(RelayAddress(raw: trimmed, baseURL: normalized, isCleartext: match.scheme == "http"))
        }
        guard !trimmed.contains("/"), !trimmed.contains("@"), !trimmed.contains("?"), !trimmed.contains("#") else {
            return .failure(.invalid(trimmed))
        }
        if let colon = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colon])
            let portText = String(trimmed[trimmed.index(after: colon)...])
            guard !host.isEmpty, !host.contains(":") else { return .failure(.invalid(trimmed)) }
            guard let port = Int(portText), (1...65535).contains(port) else { return .failure(.invalidPort(trimmed)) }
            return .success(RelayAddress(raw: trimmed, baseURL: "http://\(host):\(port)", isCleartext: true))
        }
        return .success(RelayAddress(raw: trimmed, baseURL: "http://\(trimmed):\(defaultPort)", isCleartext: true))
    }

    /// Whether `host` (lowercased) is this Mac or on a private network (loopback, `.local`,
    /// 10/8, 172.16/12, 192.168/16, 100.64/10): such a relay is reached without the system's
    /// proxy, as the Terminal reaches its servers.
    public static func isDirectLANHost(_ host: String) -> Bool {
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") { return true }
        if host.hasPrefix("10.") || host.hasPrefix("192.168.") { return true }
        let parts = host.split(separator: ".")
        guard parts.count >= 2, let second = Int(parts[1]) else { return false }
        if host.hasPrefix("172.") { return (16...31).contains(second) }
        if host.hasPrefix("100.") { return (64...127).contains(second) }
        return false
    }

    /// Relay tokens travel in an HTTP header: printable ASCII without spaces.
    public static func isValidToken(_ token: String) -> Bool {
        token.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    /// The command that deploys a relay listening on `port` (the default port for one that is
    /// no port), from `repoURL` or, without one, a placeholder to fill in: the Terminal's
    /// `relayDeployCommand`. The repository comes from `FUGUE_RELAY_GIT_URL` of the app showing
    /// the settings, as the Terminal reads its own.
    public static func deployCommand(port: Int, repoURL: String? = ProcessInfo.processInfo.environment["FUGUE_RELAY_GIT_URL"]) -> String {
        let resolvedPort = (1...65535).contains(port) ? port : defaultPort
        let repo = (repoURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return "git archive --remote=\(repo.isEmpty ? SL("<fugue-repo-url>") : repo) main relay/deploy.sh | tar -xO | bash -s -- --port \(resolvedPort)"
    }
}

/// QR codes: drawn for links, read from images for the add-host dialog.
public enum ServerSettingsQRCode {
    private static let context = CIContext()

    /// A QR code of `text`, `scale` points per module, black on white.
    public static func image(for text: String, scale: CGFloat = 6) -> NSImage? {
        guard let data = text.data(using: .utf8), let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }

    /// A QR code of `text` drawn `dimension` points wide, as the Terminal draws its Web Shell and
    /// Feishu codes (`FeishuQRCodeGenerator.generateImage`): scaled to the size rather than by
    /// whole modules, with the lower correction level for long links so they stay easy to scan.
    public static func image(for text: String, dimension: CGFloat) -> NSImage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8), let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue(data.count > 260 ? "L" : "M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let extent = output.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: dimension / extent.width, y: dimension / extent.height))
        let image = NSImage(size: NSSize(width: dimension, height: dimension))
        image.addRepresentation(NSCIImageRep(ciImage: scaled))
        return image
    }

    /// The texts of the QR codes in `image`, read on a white margin when the code has none.
    public static func decode(_ image: CGImage) -> [String] {
        let source = CIImage(cgImage: image)
        let found = messages(in: source)
        if !found.isEmpty { return found }
        let margin = max(source.extent.width, source.extent.height) * 0.1
        let canvas = source.extent.insetBy(dx: -margin, dy: -margin)
        return messages(in: source.composited(over: CIImage(color: CIColor.white).cropped(to: canvas)))
    }

    public static func decode(_ image: NSImage) -> [String] {
        var rect = NSRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return [] }
        return decode(cg)
    }

    /// The QR codes in an image on `pasteboard` (an image, or a copied image file); nil when it
    /// holds no image.
    public static func decode(pasteboard: NSPasteboard) -> [String]? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]) as? [URL], let url = urls.first, let image = NSImage(contentsOf: url) {
            return decode(image)
        }
        guard let image = (pasteboard.readObjects(forClasses: [NSImage.self]) as? [NSImage])?.first else { return nil }
        return decode(image)
    }

    private static func messages(in image: CIImage) -> [String] {
        guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else { return [] }
        return detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }.filter { !$0.isEmpty }
    }

    /// The address and token a pairing link holds (`…?token=…`): the address without its query.
    public static func splitToken(_ link: String) -> (address: String, token: String?) {
        guard var components = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              let token = components.queryItems?.first(where: { $0.name == "token" })?.value else {
            return (link.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        }
        components.queryItems = components.queryItems?.filter { $0.name != "token" }
        if components.queryItems?.isEmpty == true { components.queryItems = nil }
        var address = components.string ?? link
        if address.hasSuffix("/mobile") { address.removeLast("/mobile".count) }
        return (address, token.isEmpty ? nil : token)
    }

    /// A link with its token hidden, for showing on screen.
    public static func maskingToken(in url: String) -> String {
        guard var comps = URLComponents(string: url), let items = comps.queryItems,
              items.contains(where: { $0.name == "token" }) else { return url }
        comps.queryItems = items.map { $0.name == "token" ? URLQueryItem(name: "token", value: "••••••") : $0 }
        return comps.string?.removingPercentEncoding ?? url
    }
}
