import Foundation

// What the Terminal app's updater (`apps/macos/Sources/Terminal/AppUpdater.swift`) and the headless updater
// (`apps/macos/Sources/FugueUpdater`, run by the "Fugue Server" menu bar helper while the Terminal app is
// closed) must agree on: which settings there are, where they are kept, and how the feed is
// derived from them. Both import this module, so neither can drift from the other.

/// How aggressively Fugue handles discovered updates (aligned with Build 2061).
public enum AppUpdateAutomation: String, CaseIterable, Codable, Equatable, Identifiable, Sendable {
    case notify
    case download
    case install

    public var id: String { rawValue }
}

/// Release stream consulted by Sparkle (`appcast.xml` vs `appcast-beta.xml`).
/// Production builds default to `.stable`; internal testers can opt into `.beta`
/// via `defaults write local.fugue.terminal updateChannel beta` without exposing
/// beta builds to users on the stable channel.
public enum AppUpdateChannel: String, CaseIterable, Codable, Equatable, Identifiable, Sendable {
    case stable
    case beta

    public var id: String { rawValue }

    /// Derives the effective appcast URL for `channel` from a base `SUFeedURL`.
    public static func feedURLString(baseFeedURL: String, channel: AppUpdateChannel) -> String {
        guard channel == .beta,
              var components = URLComponents(string: baseFeedURL) else {
            return baseFeedURL
        }
        let path = components.path
        if path.hasSuffix("/appcast-beta.xml") || path == "appcast-beta.xml" {
            return baseFeedURL
        } else if path.hasSuffix("/appcast.xml") {
            components.path = String(path.dropLast("appcast.xml".count)) + "appcast-beta.xml"
        } else if path.hasSuffix(".xml") {
            components.path = String(path.dropLast(".xml".count)) + "-beta.xml"
        } else if path.hasSuffix("/") {
            components.path = path + "appcast-beta.xml"
        } else {
            components.path = path + "/appcast-beta.xml"
        }
        return components.string ?? baseFeedURL
    }
}

public enum AppUpdateNetworkPauseReason: String, Equatable, Sendable {
    case hotspot
    case lowDataMode
}

public enum AppUpdateNetworkPolicy {
    public static func pauseReason(
        isExpensive: Bool,
        isConstrained: Bool,
        userInitiated: Bool
    ) -> AppUpdateNetworkPauseReason? {
        guard !userInitiated else { return nil }
        if isConstrained { return .lowDataMode }
        if isExpensive { return .hotspot }
        return nil
    }
}

/// The update settings of one install, as kept in the Terminal app's defaults domain (the
/// identifier of `Fugue.app`) and in its `Info.plist`.
public struct AppUpdateSettings: Equatable, Sendable {
    public static let automationDefaultsKey = "updateAutomation"
    public static let channelDefaultsKey = "updateChannel"
    public static let feedURLDefaultsKey = "updateFeedURL"
    /// How often the feed is asked at most, whoever asks: Sparkle keeps the time of the last
    /// check in the same defaults domain (`SULastCheckTime`).
    public static let checkIntervalSeconds: TimeInterval = 6 * 60 * 60 // 6 hours

    public var automation: AppUpdateAutomation
    public var channel: AppUpdateChannel
    /// The appcast to ask; nil when the bundle names none (local builds).
    public var feedURLString: String?
    /// Sparkle's Ed25519 public key (`SUPublicEDKey`); nil when the bundle carries none.
    public var publicEDKey: String?

    /// True only when the bundle carries both a valid feed URL and a Sparkle Ed25519 public key.
    public var isConfigured: Bool { feedURLString != nil && publicEDKey != nil }

    public init(automation: AppUpdateAutomation = .download, channel: AppUpdateChannel = .stable,
                feedURLString: String? = nil, publicEDKey: String? = nil) {
        self.automation = automation
        self.channel = channel
        self.feedURLString = feedURLString
        self.publicEDKey = publicEDKey
    }

    /// The settings as the Terminal app resolves them. `defaultsValue` reads a string from its
    /// defaults domain; `infoDictionary` is its `Info.plist`.
    public init(defaultsValue: (String) -> String?, infoDictionary: [String: Any]) {
        automation = defaultsValue(Self.automationDefaultsKey).flatMap(AppUpdateAutomation.init(rawValue:)) ?? .download
        channel = Self.channel(fromDefaultsValue: defaultsValue(Self.channelDefaultsKey)) ?? .stable
        feedURLString = Self.resolvedFeedURLString(
            customFeedURL: defaultsValue(Self.feedURLDefaultsKey),
            baseFeedURL: infoDictionary["SUFeedURL"] as? String,
            channel: channel)
        publicEDKey = Self.publicEDKey(infoDictionary["SUPublicEDKey"] as? String)
    }

    /// The channel a stored `updateChannel` names (`defaults write … updateChannel beta`), if any.
    public static func channel(fromDefaultsValue raw: String?) -> AppUpdateChannel? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        return AppUpdateChannel(rawValue: raw)
    }

    /// The appcast to ask: a valid custom `updateFeedURL` as it is, else the bundle's `SUFeedURL`
    /// for `channel`. Nil when neither is an http(s) URL.
    public static func resolvedFeedURLString(customFeedURL: String?, baseFeedURL: String?,
                                             channel: AppUpdateChannel) -> String? {
        if let customRaw = customFeedURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           isValidHTTPFeedURL(customRaw) {
            return customRaw
        }
        let base = (baseFeedURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidHTTPFeedURL(base) else {
            return nil
        }
        return AppUpdateChannel.feedURLString(baseFeedURL: base, channel: channel)
    }

    public static func isValidHTTPFeedURL(_ raw: String) -> Bool {
        guard !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              url.host?.isEmpty == false else {
            return false
        }
        return true
    }

    public static func publicEDKey(_ raw: String?) -> String? {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
