import Foundation

struct FeishuImageReference: Equatable, Hashable, Sendable {
    var messageID: String
    var imageKey: String
}

struct FeishuDownloadedImage: Equatable, Sendable {
    let url: URL
    let contentType: String
    let byteCount: Int
}

enum FeishuImageDownloadError: LocalizedError, Equatable, Sendable {
    case notConfigured
    case invalidReference
    case httpStatus(Int)
    case unexpectedContentType(String)
    case tooLarge(maxBytes: Int)
    case emptyBody
    case storageFailure(String)
    case unsupported

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return L("Feishu bot credentials are not configured.")
        case .invalidReference:
            return L("Image message is missing a valid message_id or image_key.")
        case .httpStatus(let code):
            if code == 401 || code == 403 {
                return L(format: "Feishu denied image download (HTTP %d). Check that the bot has the im:resource permission.", code)
            }
            return L(format: "Feishu image download failed with HTTP %d.", code)
        case .unexpectedContentType(let contentType):
            let shown = contentType.isEmpty ? "unknown" : contentType
            return L(format: "Feishu returned a non-image response (%@). Check that the bot has the im:resource permission.", shown)
        case .tooLarge(let maxBytes):
            let mb = max(1, maxBytes / 1_048_576)
            return L(format: "Image exceeds the %d MB size limit.", mb)
        case .emptyBody:
            return L("Feishu returned an empty image body.")
        case .storageFailure(let detail):
            return L(format: "Failed to save downloaded image locally: %@", detail)
        case .unsupported:
            return L("Image download is not supported by the active Feishu transport.")
        }
    }
}

/// Streams inbound Feishu/Lark image resources to a private temporary directory (`0o700` dir,
/// `0o600` files) with MIME validation, a strict size cap, and automatic stale-file cleanup.
final class FeishuInboundImageDownloader: Sendable {
    static let defaultMaxBytes = 20 * 1_048_576
    static let defaultMaxAge: TimeInterval = 3600
    static let defaultMaxImagesPerMessage = 8

    static var defaultDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("Fugue/FeishuInboundImages", isDirectory: true)
    }

    private let session: URLSession
    let directory: URL
    let maxBytes: Int
    let maxAge: TimeInterval

    init(
        session: URLSession? = nil,
        directory: URL = defaultDirectory,
        maxBytes: Int = defaultMaxBytes,
        maxAge: TimeInterval = defaultMaxAge
    ) {
        self.session = session ?? FeishuURLSessions.sharedMediaHTTP
        self.directory = directory
        self.maxBytes = maxBytes
        self.maxAge = maxAge
    }

    func download(url: URL, bearerToken: String) async throws -> FeishuDownloadedImage {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

        let (asyncBytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw FeishuImageDownloadError.httpStatus(0)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw FeishuImageDownloadError.httpStatus(http.statusCode)
        }

        let rawContentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        let contentType = Self.normalizedContentType(rawContentType)
        guard contentType.hasPrefix("image/") else {
            throw FeishuImageDownloadError.unexpectedContentType(rawContentType)
        }

        if http.expectedContentLength > 0 && http.expectedContentLength > Int64(maxBytes) {
            throw FeishuImageDownloadError.tooLarge(maxBytes: maxBytes)
        }

        try prepareDirectoryAndSweepStaleFiles()

        let ext = Self.fileExtension(for: contentType)
        let destination = directory.appendingPathComponent("feishu-img-\(UUID().uuidString.lowercased()).\(ext)")

        let created = FileManager.default.createFile(
            atPath: destination.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        guard created else {
            throw FeishuImageDownloadError.storageFailure(destination.lastPathComponent)
        }

        let fileHandle: FileHandle
        do {
            fileHandle = try FileHandle(forWritingTo: destination)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw FeishuImageDownloadError.storageFailure(error.localizedDescription)
        }

        var totalBytes = 0
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)

        do {
            for try await byte in asyncBytes {
                totalBytes += 1
                if totalBytes > maxBytes {
                    throw FeishuImageDownloadError.tooLarge(maxBytes: maxBytes)
                }
                buffer.append(byte)
                if buffer.count >= 64 * 1024 {
                    try fileHandle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            if !buffer.isEmpty {
                try fileHandle.write(contentsOf: buffer)
            }
            try fileHandle.close()
        } catch {
            try? fileHandle.close()
            try? FileManager.default.removeItem(at: destination)
            if let downloadError = error as? FeishuImageDownloadError {
                throw downloadError
            }
            throw FeishuImageDownloadError.storageFailure(error.localizedDescription)
        }

        guard totalBytes > 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw FeishuImageDownloadError.emptyBody
        }

        return FeishuDownloadedImage(url: destination, contentType: contentType, byteCount: totalBytes)
    }

    func sweepStaleFiles(now: Date = Date()) {
        guard maxAge > 0 else { return }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let cutoff = now.addingTimeInterval(-maxAge)
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate,
                  modified < cutoff else {
                continue
            }
            try? fm.removeItem(at: entry)
        }
    }

    private func prepareDirectoryAndSweepStaleFiles() throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            throw FeishuImageDownloadError.storageFailure(error.localizedDescription)
        }
        sweepStaleFiles()
    }

    static func normalizedContentType(_ raw: String) -> String {
        raw.split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
    }

    static func fileExtension(for normalizedContentType: String) -> String {
        switch normalizedContentType {
        case "image/jpeg", "image/jpg":
            return "jpg"
        case "image/png":
            return "png"
        case "image/gif":
            return "gif"
        case "image/webp":
            return "webp"
        case "image/heic", "image/heif":
            return "heic"
        case "image/bmp":
            return "bmp"
        case "image/tiff":
            return "tiff"
        default:
            return "img"
        }
    }
}
