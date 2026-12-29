import Foundation
import FugueCodingAgents
import FugueControlProtocol

/// Shared scoped path validation and JSON hook file helpers for `AgentIntegrationInstaller` and `AgentTurnHookInstaller`.
enum AgentHookFileStore {
    static func shellQuote(_ text: String) -> String {
        AgentShellQuoting.singleQuoted(text)
    }

    static func validateScopedPath(_ url: URL, under root: URL, outsideScopeMessage: String) throws {
        let normalizedRoot = root.standardizedFileURL
        let normalizedURL = url.standardizedFileURL
        guard normalizedURL.path.hasPrefix(normalizedRoot.path + "/") else {
            throw LocalControlFailure(outsideScopeMessage)
        }
        if let link = firstLink(to: normalizedURL, under: normalizedRoot) {
            throw LocalControlFailure("Leave symbolic-link configuration unchanged: " + link)
        }
    }

    /// The first symbolic link on the way from `root` to `url`, `url` included.
    static func firstLink(to url: URL, under root: URL) -> String? {
        var current = root.standardizedFileURL
        for part in url.standardizedFileURL.path.dropFirst(current.path.count).split(separator: "/") {
            current.appendPathComponent(String(part))
            if let attributes = try? FileManager.default.attributesOfItem(atPath: current.path),
               attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                return current.path
            }
        }
        return nil
    }

    /// `path` with its links followed, also when what they lead to is not there (yet). After
    /// `links` of them the rest is taken as it is.
    static func realPath(_ path: String, links: Int = 16) -> String {
        if let real = realpath(path, nil) {
            defer { free(real) }
            return String(cString: real)
        }
        let parent = (path as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent != path else { return path }
        if links > 0, let to = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
            return realPath(to.hasPrefix("/") ? to : parent + "/" + to, links: links - 1)
        }
        return realPath(parent, links: links) + "/" + (path as NSString).lastPathComponent
    }

    static func isASCIIWhitespaceOnly(_ data: Data) -> Bool {
        data.allSatisfy { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }
    }

    static func readScopedData(at url: URL, under root: URL, outsideScopeMessage: String) throws -> Data? {
        try validateScopedPath(url, under: root, outsideScopeMessage: outsideScopeMessage)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    static func readJSONObject(at url: URL, invalidObjectMessage: String) throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        if isASCIIWhitespaceOnly(data) { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalControlFailure(invalidObjectMessage)
        }
        return object
    }

    static func encodeJSONObject(
        _ object: [String: Any],
        options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys]
    ) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: options)
        data.append(0x0A)
        return data
    }
}
