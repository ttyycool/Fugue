import Foundation

struct DeveloperPreferences: Codable, Equatable {
    var format = "fugue-developer-v1"
    var enabled = false
    /// Legacy v1 fields retained for decoding & one-time migration after Cursor Shaders moved to Terminal › Cursor.
    var cursorShadersEnabled = false
    var cursorShader: CursorShaderChoice = .comet
    var metalTerminalRenderer = false
    static let standard = Self()
    static let didChange = Notification.Name("FugueDeveloperPreferencesChanged")
    var json: [String: Any] {
        [
            "format": format,
            "enabled": enabled,
            "cursorShadersEnabled": cursorShadersEnabled,
            "cursorShader": cursorShader.rawValue,
            "metalTerminalRenderer": metalTerminalRenderer
        ]
    }
    init(
        format: String = "fugue-developer-v1", enabled: Bool = false, cursorShadersEnabled: Bool = false,
        cursorShader: CursorShaderChoice = .comet, metalTerminalRenderer: Bool = false
    ) {
        self.format = format
        self.enabled = enabled
        self.cursorShadersEnabled = cursorShadersEnabled
        self.cursorShader = cursorShader
        self.metalTerminalRenderer = metalTerminalRenderer
    }
    private enum CodingKeys: String, CodingKey {
        case format, enabled, cursorShadersEnabled, cursorShader, metalTerminalRenderer
    }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(String.self, forKey: .format)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        cursorShadersEnabled = try container.decodeIfPresent(Bool.self, forKey: .cursorShadersEnabled) ?? false
        cursorShader = try container.decodeIfPresent(CursorShaderChoice.self, forKey: .cursorShader) ?? .comet
        metalTerminalRenderer = try container.decodeIfPresent(Bool.self, forKey: .metalTerminalRenderer) ?? false
    }
    static func load(_ defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: "developer"),
            let value = try? JSONDecoder().decode(Self.self, from: data), value.format == standard.format
        else { return .standard }
        return value
    }
}
struct DeveloperInstallation {
    let version: String, build: String, bundle: String, cli: String, helper: String, endpoint: String
    init(bundle source: Bundle = .main, endpoint: String?) {
        version = source.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        build = source.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unpackaged"
        bundle = source.bundleURL.path
        cli = source.bundleURL.appendingPathComponent("Contents/Resources/bin/fugue").path
        helper = source.bundleURL.appendingPathComponent("Contents/Helpers/FuguePTYLauncher").path
        self.endpoint =
            endpoint.map {
                var value = URLComponents()
                value.scheme = "unix"
                value.host = ""
                value.path = $0
                return value.string ?? ""
            } ?? ""
    }
    var cliReady: Bool { FileManager.default.isExecutableFile(atPath: cli) }
    var helperReady: Bool { FileManager.default.isExecutableFile(atPath: helper) }
    var details: String {
        "Fugue \(version) (\(build))\nApp: \(bundle)\nCLI: \(cli)\nPTY launcher: \(helper)\nLocal API: \(endpoint)"
    }
}
