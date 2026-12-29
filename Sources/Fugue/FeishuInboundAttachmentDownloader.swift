import Foundation

enum FeishuInboundAttachmentKind: String, Codable, Equatable, Hashable, Sendable {
    case file
    case audio
}

struct FeishuFileReference: Equatable, Hashable, Sendable {
    var messageID: String
    var fileKey: String
    var fileName: String?
    var kind: FeishuInboundAttachmentKind
    var durationMs: Int?

    init(
        messageID: String,
        fileKey: String,
        fileName: String? = nil,
        kind: FeishuInboundAttachmentKind = .file,
        durationMs: Int? = nil
    ) {
        self.messageID = messageID
        self.fileKey = fileKey
        self.fileName = fileName
        self.kind = kind
        self.durationMs = durationMs
    }
}

struct FeishuDownloadedAttachment: Equatable, Sendable {
    let url: URL
    let fileName: String
    let contentType: String
    let byteCount: Int
    let kind: FeishuInboundAttachmentKind
    let durationMs: Int?
}

enum FeishuAttachmentDownloadError: LocalizedError, Equatable, Sendable {
    case notConfigured
    case invalidReference
    case httpStatus(Int)
    case tooLarge(maxBytes: Int)
    case emptyBody
    case storageFailure(String)
    case unsupported

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return L("Feishu bot credentials are not configured.")
        case .invalidReference:
            return L("Attachment message is missing a valid message_id or file_key.")
        case .httpStatus(let code):
            if code == 401 || code == 403 {
                return L(format: "Feishu denied attachment download (HTTP %d). Check that the bot has the im:resource permission.", code)
            }
            return L(format: "Feishu attachment download failed with HTTP %d.", code)
        case .tooLarge(let maxBytes):
            let mb = max(1, maxBytes / 1_048_576)
            return L(format: "Attachment exceeds the %d MB size limit.", mb)
        case .emptyBody:
            return L("Feishu returned an empty attachment body.")
        case .storageFailure(let detail):
            return L(format: "Failed to save downloaded attachment locally: %@", detail)
        case .unsupported:
            return L("Attachment download is not supported by the active Feishu transport.")
        }
    }
}

/// Streams inbound Feishu/Lark file & audio resources to a private temporary directory (`0o700` dir,
/// `0o600` files) with sanitized filenames, a strict 50 MB size cap, and automatic stale-file cleanup.
final class FeishuInboundAttachmentDownloader: Sendable {
    static let defaultMaxBytes = 50 * 1_048_576
    static let defaultMaxAge: TimeInterval = 3600
    static let defaultMaxAttachmentsPerMessage = 8

    static var defaultDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("Fugue/FeishuInboundAttachments", isDirectory: true)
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

    func download(
        url: URL,
        bearerToken: String,
        preferredFileName: String?,
        kind: FeishuInboundAttachmentKind,
        durationMs: Int? = nil
    ) async throws -> FeishuDownloadedAttachment {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 45
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

        let (asyncBytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw FeishuAttachmentDownloadError.httpStatus(0)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw FeishuAttachmentDownloadError.httpStatus(http.statusCode)
        }

        if http.expectedContentLength > 0 && http.expectedContentLength > Int64(maxBytes) {
            throw FeishuAttachmentDownloadError.tooLarge(maxBytes: maxBytes)
        }

        let rawContentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        let contentType = FeishuInboundImageDownloader.normalizedContentType(rawContentType)

        try prepareDirectoryAndSweepStaleFiles()

        let safeName = Self.sanitizedFileName(
            preferred: preferredFileName,
            contentType: contentType,
            kind: kind
        )
        let prefix = String(UUID().uuidString.lowercased().prefix(8))
        let destination = directory.appendingPathComponent("\(prefix)-\(safeName)")

        let created = FileManager.default.createFile(
            atPath: destination.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        guard created else {
            throw FeishuAttachmentDownloadError.storageFailure(destination.lastPathComponent)
        }

        let fileHandle: FileHandle
        do {
            fileHandle = try FileHandle(forWritingTo: destination)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw FeishuAttachmentDownloadError.storageFailure(error.localizedDescription)
        }

        var totalBytes = 0
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)

        do {
            for try await byte in asyncBytes {
                totalBytes += 1
                if totalBytes > maxBytes {
                    throw FeishuAttachmentDownloadError.tooLarge(maxBytes: maxBytes)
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
            if let downloadError = error as? FeishuAttachmentDownloadError {
                throw downloadError
            }
            throw FeishuAttachmentDownloadError.storageFailure(error.localizedDescription)
        }

        guard totalBytes > 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw FeishuAttachmentDownloadError.emptyBody
        }

        return FeishuDownloadedAttachment(
            url: destination,
            fileName: safeName,
            contentType: contentType,
            byteCount: totalBytes,
            kind: kind,
            durationMs: durationMs
        )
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
            throw FeishuAttachmentDownloadError.storageFailure(error.localizedDescription)
        }
        sweepStaleFiles()
    }

    /// Produces a safe single path component (no slashes, NULs, control chars, or `..`)
    /// preserving the original filename and extension whenever possible.
    static func sanitizedFileName(
        preferred: String?,
        contentType: String,
        kind: FeishuInboundAttachmentKind
    ) -> String {
        let rawBase: String
        if let preferred, !preferred.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawBase = URL(fileURLWithPath: preferred).lastPathComponent
        } else {
            rawBase = ""
        }

        var cleanedScalars: [UnicodeScalar] = []
        cleanedScalars.reserveCapacity(rawBase.unicodeScalars.count)
        for scalar in rawBase.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || scalar == "/" || scalar == "\\" || scalar == ":" {
                cleanedScalars.append("_")
            } else {
                cleanedScalars.append(scalar)
            }
        }
        var sanitized = String(String.UnicodeScalarView(cleanedScalars))
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if sanitized.isEmpty || sanitized == "." || sanitized == ".." {
            let defaultExt = defaultExtension(for: contentType, kind: kind)
            sanitized = kind == .audio ? "voice.\(defaultExt)" : "attachment.\(defaultExt)"
        } else if !sanitized.contains("."), kind == .audio {
            sanitized += ".\(defaultExtension(for: contentType, kind: kind))"
        }
        if sanitized.count > 120 {
            let ext = URL(fileURLWithPath: sanitized).pathExtension
            let stem = URL(fileURLWithPath: sanitized).deletingPathExtension().lastPathComponent
            if !ext.isEmpty && ext.count <= 12 {
                sanitized = String(stem.prefix(100)) + "." + ext
            } else {
                sanitized = String(sanitized.prefix(120))
            }
        }
        return sanitized
    }

    static func defaultExtension(for normalizedContentType: String, kind: FeishuInboundAttachmentKind) -> String {
        switch normalizedContentType {
        case "audio/ogg", "audio/opus": return "opus"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/wav", "audio/x-wav": return "wav"
        case "audio/mp4", "audio/m4a": return "m4a"
        case "application/pdf": return "pdf"
        case "application/zip": return "zip"
        case "application/json": return "json"
        case "text/plain": return "txt"
        case "text/markdown": return "md"
        case "text/csv": return "csv"
        case "video/mp4": return "mp4"
        default:
            return kind == .audio ? "opus" : "bin"
        }
    }

    /// Infers Feishu `/im/v1/files` `file_type` parameter from filename extension.
    static func inferFeishuUploadFileType(for fileURL: URL) -> String {
        switch fileURL.pathExtension.lowercased() {
        case "opus", "ogg": return "opus"
        case "mp4": return "mp4"
        case "pdf": return "pdf"
        case "doc", "docx": return "doc"
        case "xls", "xlsx": return "xls"
        case "ppt", "pptx": return "ppt"
        default: return "stream"
        }
    }
}
