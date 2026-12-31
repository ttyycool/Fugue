import Foundation
import CTerminal

struct TerminalLink: Equatable {
    let url: URL
    var address: String { url.absoluteString }
    var needsApplicationApproval: Bool {
        !["http", "https", "mailto", "file"].contains(url.scheme?.lowercased() ?? "")
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private static func decodedForValidation(_ address: String) -> String? {
        let bytes = Array(address.utf8)
        var decoded: [UInt8] = [], index = 0
        func hex(_ value: UInt8) -> UInt8? {
            switch value {
            case 48...57: return value - 48
            case 65...70: return value - 55
            case 97...102: return value - 87
            default: return nil
            }
        }
        while index < bytes.count {
            if bytes[index] == 37 {
                guard index + 2 < bytes.count, let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) else { return nil }
                decoded.append(high * 16 + low); index += 3
            } else { decoded.append(bytes[index]); index += 1 }
        }
        // Opaque URI path bytes are valid; replacement decoding still exposes real controls/bidi.
        return String(decoding: decoded, as: UTF8.self)
    }

    static func read(_ terminal: OpaquePointer, column: Int, row: Int, overscan: Bool = false) -> TerminalLink? {
        var context = TCLinkContext(), count = 0
        let reader = overscan ? tc_terminal_link_context_scrolling : tc_terminal_link_context
        guard let buffer = reader(terminal, Int32(clamping: column), Int32(clamping: row), &context, &count) else { return nil }
        defer { tc_buffer_free(buffer, count) }
        let data = Data(bytes: buffer, count: count)
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        if context.explicit_uri { return validated(text) }
        guard context.byte_offset < count,
              let prefix = String(data: data.prefix(context.byte_offset), encoding: .utf8) else { return nil }
        let offset = prefix.utf16.count
        let source = text as NSString
        for match in detector?.matches(in: text, range: NSRange(location: 0, length: source.length)) ?? [] {
            if NSLocationInRange(offset, match.range) {
                let address = source.substring(with: match.range)
                // NSDataDetector recognizes bare email addresses as mailto links.
                // Do not normalize rejected explicit schemes through a fallback.
                if match.url?.scheme?.lowercased() == "mailto", !address.contains(":") {
                    return validated("mailto:" + address)
                }
                return validated(address)
            }
        }
        return nil
    }

    static func validated(_ address: String) -> TerminalLink? {
        func forbidden(_ scalar: Unicode.Scalar) -> Bool {
            scalar.value < 32 || (127...159).contains(scalar.value) ||
            (0x200b...0x200f).contains(scalar.value) || (0x2028...0x202e).contains(scalar.value) ||
            (0x2066...0x2069).contains(scalar.value) || scalar.value == 0xfeff
        }
        guard !address.isEmpty, address.utf8.count <= 65536,
              !address.unicodeScalars.contains(where: { forbidden($0) || $0.properties.isWhitespace }),
              !address.contains("\\"), let decoded = decodedForValidation(address),
              !decoded.unicodeScalars.contains(where: forbidden),
              let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(),
              parts.user == nil, parts.password == nil,
              let url = parts.url else { return nil }
        if let host = parts.host {
            guard !host.contains(where: { "/\\@?#%".contains($0) }),
                  !host.unicodeScalars.contains(where: { forbidden($0) || $0.properties.isWhitespace }) else { return nil }
        }
        switch scheme {
        case "http", "https":
            guard let host = parts.host, !host.isEmpty,
                  parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        case "mailto":
            guard parts.host == nil, parts.port == nil,
                  !parts.path.isEmpty || !(parts.query ?? "").isEmpty else { return nil }
        case "file":
            guard parts.path.hasPrefix("/"), parts.port == nil,
                  parts.host == nil || parts.host == "" || parts.host?.lowercased() == "localhost" else { return nil }
        case "javascript", "data", "vbscript", "about", "blob", "ssh", "telnet", "rlogin": return nil
        default:
            guard parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        }
        return TerminalLink(url: url)
    }
}
