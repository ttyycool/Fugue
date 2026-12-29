import AppKit

enum TerminalDropPayload {
    static func read(from board: NSPasteboard) -> String? {
        let promises = Set(NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        guard promises.isDisjoint(with: board.types ?? []),
              let items = board.pasteboardItems, !items.isEmpty else { return nil }
        if items.contains(where: { $0.types.contains(.fileURL) }) {
            var paths: [String] = []
            for item in items {
                // URL.path leaves encoded NUL untouched; validate the explicitly decoded URI path.
                guard let value = item.string(forType: .fileURL), let url = URL(string: value),
                      url.isFileURL, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      parts.host == nil || parts.host == "" || parts.host?.lowercased() == "localhost",
                      parts.user == nil, parts.password == nil, parts.port == nil,
                      parts.query == nil, parts.fragment == nil,
                      let path = parts.percentEncodedPath.removingPercentEncoding, path.hasPrefix("/"),
                      !path.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) else { return nil }
                paths.append("'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'")
            }
            return paths.joined(separator: " ") + " "
        }
        var texts: [String] = []
        for item in items {
            guard let text = item.string(forType: .string) else { return nil }
            texts.append(text)
        }
        guard texts.contains(where: { !$0.isEmpty }) else { return nil }
        return texts.joined(separator: "\n")
    }
}
