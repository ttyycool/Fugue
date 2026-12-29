import Combine
import Foundation

/// Shared contract for JSON-encoded `UserDefaults` preference structs that sync
/// across workspace sessions via `NotificationCenter`.
public protocol CodablePreference: Codable, Equatable {
    static var defaultsKey: String { get }
    static var standard: Self { get }
    static var didChange: Notification.Name { get }
    var isValidPreference: Bool { get }
    func normalizedPreference() -> Self
    static func loadPreference(from defaults: UserDefaults) -> Self
}

public extension CodablePreference {
    var isValidPreference: Bool { true }
    func normalizedPreference() -> Self { self }

    static func loadPreference(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(Self.self, from: data),
              decoded.isValidPreference else {
            return standard
        }
        return decoded.normalizedPreference()
    }

    @discardableResult
    func savePreference(to defaults: UserDefaults, notify: Bool = true) -> Bool {
        guard isValidPreference else { return false }
        let normalized = normalizedPreference()
        guard let data = try? JSONEncoder().encode(normalized) else { return false }
        defaults.set(data, forKey: Self.defaultsKey)
        if notify {
            NotificationCenter.default.post(name: Self.didChange, object: defaults)
        }
        return true
    }

    /// Observes cross-session preference changes scoped to `defaults` on the main run loop.
    static func observe(
        in defaults: UserDefaults,
        onChange: @escaping (Self) -> Void
    ) -> AnyCancellable {
        NotificationCenter.default.publisher(for: didChange, object: defaults)
            .receive(on: RunLoop.main)
            .sink { _ in
                onChange(Self.loadPreference(from: defaults))
            }
    }
}

public extension Encodable {
    func toJSONObject() -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(self),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }
}
