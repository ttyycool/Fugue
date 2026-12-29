import AppKit
import Compression
import CoreImage
import Foundation
import FugueFoundation
import os

// MARK: - Feishu / Lark Setup Plan & Console Deep-Links

struct FeishuRegistrationAppPreset: Equatable, Sendable {
    var name: String? = nil
    var desc: String? = nil
    var avatars: [String] = []
}

/// Official Feishu/Lark registration `addons` payload carried as `addons=<base64url(gzip(json))>`
/// on the one-click app creation / incremental permission confirmation link (`@larksuiteoapi/node-sdk`).
struct FeishuRegistrationAddons: Equatable, Sendable {
    var preset: Bool? = nil
    var tenantScopes: [String] = []
    var userScopes: [String] = []
    var tenantEvents: [String] = []
    var userEvents: [String] = []
    var callbacks: [String] = []

    var isEmpty: Bool {
        tenantScopes.isEmpty
            && userScopes.isEmpty
            && tenantEvents.isEmpty
            && userEvents.isEmpty
            && callbacks.isEmpty
            && preset != false
    }

    func normalizedJSONObject() -> [String: Any]? {
        let cleanTenantScopes = Self.dedupedNonEmpty(tenantScopes)
        let cleanUserScopes = Self.dedupedNonEmpty(userScopes)
        let cleanTenantEvents = Self.dedupedNonEmpty(tenantEvents)
        let cleanUserEvents = Self.dedupedNonEmpty(userEvents)
        let cleanCallbacks = Self.dedupedNonEmpty(callbacks)

        let totalItems = cleanTenantScopes.count
            + cleanUserScopes.count
            + cleanTenantEvents.count
            + cleanUserEvents.count
            + cleanCallbacks.count
        guard totalItems > 0 || preset == false else { return nil }

        var root: [String: Any] = [:]
        if let preset {
            root["preset"] = preset
        }
        if !cleanTenantScopes.isEmpty || !cleanUserScopes.isEmpty {
            var scopesObj: [String: Any] = [:]
            if !cleanTenantScopes.isEmpty { scopesObj["tenant"] = cleanTenantScopes }
            if !cleanUserScopes.isEmpty { scopesObj["user"] = cleanUserScopes }
            root["scopes"] = scopesObj
        }
        if !cleanTenantEvents.isEmpty || !cleanUserEvents.isEmpty {
            var itemsObj: [String: Any] = [:]
            if !cleanTenantEvents.isEmpty { itemsObj["tenant"] = cleanTenantEvents }
            if !cleanUserEvents.isEmpty { itemsObj["user"] = cleanUserEvents }
            root["events"] = ["items": itemsObj]
        }
        if !cleanCallbacks.isEmpty {
            root["callbacks"] = ["items": cleanCallbacks]
        }
        return root
    }

    /// Encodes `JSON -> gzip (RFC 1952) -> URL-safe Base64 without padding`.
    func encodedQueryValue() -> String? {
        guard let object = normalizedJSONObject(),
              let jsonData = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let gzipped = Self.gzipEncode(jsonData) else {
            return nil
        }
        return gzipped.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func dedupedNonEmpty(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in values {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// Minimal RFC 1952 gzip encoder backed by Apple's `Compression` framework (raw deflate)
    /// and IEEE 802.3 CRC32.
    static func gzipEncode(_ input: Data) -> Data? {
        let srcBytes = [UInt8](input)
        let dstCapacity = max(srcBytes.count + 512, 1024)
        var deflated = [UInt8](repeating: 0, count: dstCapacity)
        let deflatedCount: Int
        if srcBytes.isEmpty {
            // Raw deflate empty block: final stored block of length 0.
            deflated[0] = 0x03
            deflated[1] = 0x00
            deflatedCount = 2
        } else {
            deflatedCount = srcBytes.withUnsafeBufferPointer { srcBuf in
                guard let srcBase = srcBuf.baseAddress else { return 0 }
                return deflated.withUnsafeMutableBufferPointer { dstBuf in
                    guard let dstBase = dstBuf.baseAddress else { return 0 }
                    return compression_encode_buffer(
                        dstBase,
                        dstBuf.count,
                        srcBase,
                        srcBuf.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            guard deflatedCount > 0 else { return nil }
        }

        let crc = crc32IEEE(srcBytes)
        let isize = UInt32(truncatingIfNeeded: srcBytes.count)

        var out = Data(capacity: 10 + deflatedCount + 8)
        // RFC 1952 header: ID1, ID2, CM=deflate(8), FLG=0, MTIME=0, XFL=0, OS=unknown(255)
        out.append(contentsOf: [0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF])
        out.append(contentsOf: deflated.prefix(deflatedCount))
        var crcLE = crc.littleEndian
        var isizeLE = isize.littleEndian
        withUnsafeBytes(of: &crcLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &isizeLE) { out.append(contentsOf: $0) }
        return out
    }

    private static let crc32Table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    private static func crc32IEEE(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32Table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

struct FeishuRegistrationRequestOptions: Equatable, Sendable {
    var sourceTag: String = "fugue"
    var appPreset: FeishuRegistrationAppPreset? = nil
    var addons: FeishuRegistrationAddons? = nil
    var createOnly: Bool = false
    var existingAppID: String? = nil
}

enum FeishuAppScopesFetchResult: Equatable, Sendable {
    case granted(tenant: Set<String>, user: Set<String>)
    case missingSelfManageScope
    case unavailable(String)
}

struct FeishuBotPermissionAudit: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case unknown
        case checking
        case complete(grantedCount: Int)
        case missingScopes(missing: [String], grantedCount: Int)
        case needsSelfManageScope(inferredMissing: [String])
        case unavailable(String)
    }

    var status: Status = .unknown
    var checkedAt: Date? = nil

    var missingScopes: [String] {
        switch status {
        case .missingScopes(let missing, _):
            return missing
        case .needsSelfManageScope(let inferred):
            return inferred
        default:
            return []
        }
    }

    var needsAttention: Bool {
        switch status {
        case .missingScopes(let missing, _):
            return !missing.isEmpty
        case .needsSelfManageScope:
            return true
        default:
            return false
        }
    }

    var isChecking: Bool {
        if case .checking = status { return true }
        return false
    }
}

enum FeishuSetupPlan {
    static let selfManageScope = "application:application:self_manage"
    static let groupAllMessageScope = "im:message.group_msg"
    static let messageResourceScope = "im:resource"

    /// Required tenant scopes for Fugue's bidirectional Feishu/Lark integration.
    static let requiredScopes: [String] = [
        selfManageScope,
        "im:message",
        "im:message:send_as_bot",
        "im:message:readonly",
        "im:message.p2p_msg:readonly",
        "im:message.group_at_msg:readonly",
        groupAllMessageScope,
        "im:message.reactions:write_only",
        "im:message.urgent",
        messageResourceScope,
        "im:chat:read",
        "im:chat:create",
        "im:chat:update",
        "im:chat:operate_as_owner"
    ]

    static let requiredTenantEventIDs: [String] = ["im.message.receive_v1"]
    static let requiredCallbackIDs: [String] = ["card.action.trigger"]

    static var defaultRegistrationAppPreset: FeishuRegistrationAppPreset {
        FeishuRegistrationAppPreset(
            name: L("{user}'s Fugue"),
            desc: L("Connect local Fugue terminal and AI coding agents with Feishu")
        )
    }

    static func defaultRegistrationAddons(
        tenantScopes: [String] = requiredScopes,
        includeEventsAndCallbacks: Bool = true
    ) -> FeishuRegistrationAddons {
        FeishuRegistrationAddons(
            preset: nil,
            tenantScopes: tenantScopes,
            userScopes: [],
            tenantEvents: includeEventsAndCallbacks ? requiredTenantEventIDs : [],
            userEvents: [],
            callbacks: includeEventsAndCallbacks ? requiredCallbackIDs : []
        )
    }

    static func scopeDescription(for scope: String) -> String {
        switch scope {
        case selfManageScope:
            return L("Read app granted permissions automatically")
        case groupAllMessageScope:
            return L("Read all group messages (@-free replies in bound threads)")
        case messageResourceScope:
            return L("Download images and media from messages")
        case "im:message":
            return L("Send and receive messages")
        case "im:message:send_as_bot":
            return L("Send cards and replies as bot")
        case "im:message:readonly":
            return L("Read quoted and forwarded messages")
        case "im:message.p2p_msg:readonly":
            return L("Receive direct messages")
        case "im:message.group_at_msg:readonly":
            return L("Receive @bot mentions in group chats")
        case "im:message.reactions:write_only":
            return L("Add typing and completion emoji reactions")
        case "im:message.urgent":
            return L("Send urgent turn notifications")
        case "im:chat:read":
            return L("Discover joined group chats")
        default:
            return scope
        }
    }

    /// One-click JSON payload for 「权限管理 → 批量导入/导出权限 → 导入权限」 in Feishu Open Platform.
    static var permissionImportJSON: String {
        let object: [String: Any] = [
            "scopes": [
                "tenant": requiredScopes,
                "user": [String]()
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            let joined = requiredScopes.map { "    \"\($0)\"" }.joined(separator: ",\n")
            return "{\n  \"scopes\" : {\n    \"tenant\" : [\n\(joined)\n    ],\n    \"user\" : []\n  }\n}"
        }
        return string
    }

    static func createAppURL(domain: FeishuBridgeDomain) -> URL {
        consoleURL(domain: domain, path: "app")
    }

    static func manageAppURL(domain: FeishuBridgeDomain, appID: String) -> URL {
        let trimmed = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return createAppURL(domain: domain) }
        return consoleURL(domain: domain, path: "app/\(trimmed)/auth")
    }

    static func scopeDeepLinkURL(
        domain: FeishuBridgeDomain,
        appID: String,
        scope: String,
        tokenType: String = "tenant"
    ) -> URL {
        let trimmedAppID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedScope = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAppID.isEmpty else { return createAppURL(domain: domain) }
        guard !trimmedScope.isEmpty else { return manageAppURL(domain: domain, appID: trimmedAppID) }
        return consoleURL(
            domain: domain,
            path: "app/\(trimmedAppID)/auth",
            queryItems: [
                URLQueryItem(name: "q", value: trimmedScope),
                URLQueryItem(name: "op_from", value: "openapi"),
                URLQueryItem(name: "token_type", value: tokenType)
            ]
        )
    }

    private static func consoleURL(
        domain: FeishuBridgeDomain,
        path: String,
        queryItems: [URLQueryItem]? = nil
    ) -> URL {
        let base = URL(string: domain.rawValue) ?? URL(string: "https://open.feishu.cn")!
        var comps = URLComponents()
        comps.scheme = base.scheme ?? "https"
        comps.host = base.host ?? "open.feishu.cn"
        comps.path = "/\(path)"
        if let queryItems, !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        return comps.url ?? URL(string: "https://open.feishu.cn/\(path)")!
    }
}

// MARK: - QR Code Generator (CoreImage CIQRCodeGenerator)

enum FeishuQRCodeGenerator {
    private struct CacheKey: Hashable {
        let text: String
        let dimension: Double
    }

    private final class ImageCache: @unchecked Sendable {
        private let cache = OSAllocatedUnfairLock(initialState: BoundedCache<CacheKey, NSImage>(capacity: 8))

        func image(for key: CacheKey) -> NSImage? {
            cache.withLock { $0[key] }
        }

        func store(_ image: NSImage, for key: CacheKey) {
            cache.withLock { $0.set(image, for: key) }
        }

        func clear() {
            cache.withLock { $0.removeAll() }
        }
    }

    private static let cache = ImageCache()

    static func clearCache() {
        cache.clear()
    }

    static func generateImage(from string: String, dimension: CGFloat = 176) -> NSImage? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let key = CacheKey(text: trimmed, dimension: Double(dimension))
        if let cached = cache.image(for: key) {
            return cached
        }
        guard let data = trimmed.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        // Longer confirmation URLs carrying compressed `addons` stay larger and easier to scan at level L.
        filter.setValue(data.count > 260 ? "L" : "M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }

        let extent = outputImage.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }

        let scaleX = dimension / extent.width
        let scaleY = dimension / extent.height
        let transformed = outputImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        let rep = NSCIImageRep(ciImage: transformed)
        let nsImage = NSImage(size: NSSize(width: dimension, height: dimension))
        nsImage.addRepresentation(rep)
        cache.store(nsImage, for: key)
        return nsImage
    }

    /// Renders a compact Unicode half-block QR code for terminal output (`fugue web qr`).
    static func generateTerminalString(from string: String) -> String? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }
        let extent = outputImage.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0, width <= 256, height <= 256 else { return nil }

        let context = CIContext(options: [.useSoftwareRenderer: true])
        var pixels = [UInt8](repeating: 255, count: width * height)
        context.render(
            outputImage,
            toBitmap: &pixels,
            rowBytes: width,
            bounds: extent,
            format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray()
        )

        let border = 1
        let totalW = width + border * 2
        let totalH = height + border * 2
        func isDark(x: Int, y: Int) -> Bool {
            let sx = x - border
            let sy = y - border
            guard sx >= 0, sx < width, sy >= 0, sy < height else { return false }
            // CIImage origin is bottom-left; flip vertically for top-to-bottom terminal rows.
            let bitmapY = (height - 1) - sy
            return pixels[bitmapY * width + sx] < 128
        }

        var lines: [String] = []
        var y = 0
        while y < totalH {
            var line = ""
            line.reserveCapacity(totalW)
            for x in 0..<totalW {
                let top = isDark(x: x, y: y)
                let bottom = (y + 1 < totalH) ? isDark(x: x, y: y + 1) : false
                switch (top, bottom) {
                case (true, true): line.append("█")
                case (true, false): line.append("▀")
                case (false, true): line.append("▄")
                case (false, false): line.append(" ")
                }
            }
            lines.append(line)
            y += 2
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - One-Click Bot OAuth Device Registration Flow

/// A bot that is a member of a group chat.
struct FeishuChatBot: Codable, Equatable, Sendable {
    /// The open ID this app sees for the bot, which is what its @mentions carry.
    var openID: String
    var name: String
}

struct FeishuDiscoveredChat: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var chatMode: String? = nil

    init(id: String, name: String, chatMode: String? = nil) {
        self.id = id
        self.name = name
        self.chatMode = chatMode
    }

    var displayLabel: String {
        name.isEmpty ? id : "\(name) (\(id))"
    }
}

enum FeishuBotRegistrationState: Equatable {
    case idle
    case requestingCode
    case waitingForScan(verificationURL: String, expireIn: Int, statusHint: String?)
    case succeeded(appID: String, openID: String?, tenantBrand: String)
    case failed(String)

    var isActive: Bool {
        switch self {
        case .requestingCode, .waitingForScan:
            return true
        case .idle, .succeeded, .failed:
            return false
        }
    }
}

protocol FeishuRegistrationHTTPClient: Sendable {
    func postForm(url: URL, parameters: [(String, String)]) async throws -> (statusCode: Int, data: Data)
}

struct URLSessionFeishuRegistrationHTTPClient: FeishuRegistrationHTTPClient {
    private let session: URLSession
    var urlSessionForTesting: URLSession { session }

    init(session: URLSession? = nil) {
        self.session = session ?? FeishuURLSessions.sharedHTTP
    }

    func postForm(url: URL, parameters: [(String, String)]) async throws -> (statusCode: Int, data: Data) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var components = URLComponents()
        components.queryItems = parameters.map { URLQueryItem(name: $0.0, value: $0.1) }
        request.httpBody = (components.percentEncodedQuery ?? "").data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (code, data)
    }
}

enum FeishuBotRegistrationFlow {
    static let defaultFeishuAccountsBase = "https://accounts.feishu.cn"
    static let defaultLarkAccountsBase = "https://accounts.larksuite.com"

    struct BeginResponse: Equatable, Sendable {
        var deviceCode: String
        var verificationURL: String
        var interval: Int
        var expireIn: Int
    }

    struct PollCredentials: Equatable, Sendable {
        var appID: String
        var appSecret: String
        var tenantBrand: String
        var openID: String
    }

    enum PollOutcome: Equatable, Sendable {
        case pending(tenantBrand: String?)
        case slowDown(tenantBrand: String?)
        case completed(PollCredentials)
        case failed(code: String, message: String)
    }

    static func accountsDomain(for domain: FeishuBridgeDomain) -> String {
        switch domain {
        case .feishu: return defaultFeishuAccountsBase
        case .lark: return defaultLarkAccountsBase
        }
    }

    static func begin(
        accountsBase: String,
        sourceTag: String = "fugue",
        options: FeishuRegistrationRequestOptions? = nil,
        httpClient: FeishuRegistrationHTTPClient = URLSessionFeishuRegistrationHTTPClient()
    ) async throws -> BeginResponse {
        let endpoint = try FeishuEndpoint.appRegistration(accountsBase: accountsBase)

        // Optional init probe (matches Lark OAuth device flow convention)
        _ = try? await httpClient.postForm(url: endpoint, parameters: [("action", "init")])

        let (status, data) = try await httpClient.postForm(url: endpoint, parameters: [
            ("action", "begin"),
            ("archetype", "PersonalAgent"),
            ("auth_method", "client_secret"),
            ("request_user_info", "open_id")
        ])

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FeishuBridgeError.httpFailure(status, "Invalid registration response")
        }

        if status < 200 || status >= 300 {
            let errCode = (json["error"] as? String) ?? "http_\(status)"
            let desc = (json["error_description"] as? String) ?? "Failed to start one-click bot registration"
            throw FeishuBridgeError.apiError(status, "\(errCode): \(desc)")
        }

        let deviceCode = (json["device_code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawURI = (json["verification_uri_complete"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !deviceCode.isEmpty, !rawURI.isEmpty else {
            throw FeishuBridgeError.apiError(-1, "Missing device_code or verification_uri_complete")
        }

        let interval = max(1, (json["interval"] as? Int) ?? 5)
        let expireIn = max(30, (json["expire_in"] as? Int) ?? (json["expires_in"] as? Int) ?? 600)
        var effectiveOptions = options ?? FeishuRegistrationRequestOptions(sourceTag: sourceTag)
        if options == nil {
            effectiveOptions.sourceTag = sourceTag
        }
        let decoratedURL = decorateVerificationURI(rawURI, options: effectiveOptions)

        return BeginResponse(
            deviceCode: deviceCode,
            verificationURL: decoratedURL,
            interval: interval,
            expireIn: expireIn
        )
    }

    static func pollOnce(
        accountsBase: String,
        deviceCode: String,
        httpClient: FeishuRegistrationHTTPClient = URLSessionFeishuRegistrationHTTPClient()
    ) async throws -> PollOutcome {
        let endpoint = try FeishuEndpoint.appRegistration(accountsBase: accountsBase)

        let (_, data) = try await httpClient.postForm(url: endpoint, parameters: [
            ("action", "poll"),
            ("device_code", deviceCode)
        ])

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .pending(tenantBrand: nil)
        }

        let userInfo = json["user_info"] as? [String: Any]
        let tenantBrand = (userInfo?["tenant_brand"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let openID = (userInfo?["open_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if let clientID = (json["client_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let clientSecret = (json["client_secret"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !clientID.isEmpty, !clientSecret.isEmpty {
            return .completed(PollCredentials(
                appID: clientID,
                appSecret: clientSecret,
                tenantBrand: (tenantBrand?.isEmpty == false) ? tenantBrand! : "feishu",
                openID: openID
            ))
        }

        let errorCode = (json["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let errorDesc = (json["error_description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        switch errorCode {
        case "", "authorization_pending":
            return .pending(tenantBrand: tenantBrand)
        case "slow_down":
            return .slowDown(tenantBrand: tenantBrand)
        case "access_denied":
            return .failed(code: errorCode, message: errorDesc.isEmpty ? L("Authorization was denied in Feishu.") : errorDesc)
        case "expired_token":
            return .failed(code: errorCode, message: errorDesc.isEmpty ? L("QR code expired. Please generate a new one.") : errorDesc)
        default:
            return .failed(code: errorCode, message: errorDesc.isEmpty ? errorCode : errorDesc)
        }
    }

    static func decorateVerificationURI(_ rawURI: String, source: String) -> String {
        decorateVerificationURI(rawURI, options: FeishuRegistrationRequestOptions(sourceTag: source))
    }

    static func decorateVerificationURI(_ rawURI: String, options: FeishuRegistrationRequestOptions) -> String {
        guard var components = URLComponents(string: rawURI) else { return rawURI }
        var items = components.queryItems ?? []
        func upsert(_ name: String, _ value: String) {
            if let idx = items.firstIndex(where: { $0.name == name }) {
                items[idx].value = value
            } else {
                items.append(URLQueryItem(name: name, value: value))
            }
        }
        upsert("from", "sdk")
        upsert("tp", "sdk")
        let cleanSource = options.sourceTag.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        upsert("source", cleanSource.isEmpty ? "node-sdk" : "node-sdk/\(cleanSource)")

        if let preset = options.appPreset {
            let avatars = preset.avatars
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(6)
            if !avatars.isEmpty {
                items.removeAll { $0.name == "avatar" }
                for avatarURL in avatars {
                    items.append(URLQueryItem(name: "avatar", value: avatarURL))
                }
            }
            if let name = preset.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                upsert("name", name)
            }
            if let desc = preset.desc?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                upsert("desc", desc)
            }
        }

        if let addons = options.addons, let encoded = addons.encodedQueryValue() {
            upsert("addons", encoded)
        }

        if options.createOnly {
            upsert("createOnly", "true")
            items.removeAll { $0.name == "clientID" }
        } else if let appID = options.existingAppID?.trimmingCharacters(in: .whitespacesAndNewlines), !appID.isEmpty {
            upsert("clientID", appID)
            items.removeAll { $0.name == "createOnly" }
        }

        components.queryItems = items
        return components.url?.absoluteString ?? rawURI
    }
}
