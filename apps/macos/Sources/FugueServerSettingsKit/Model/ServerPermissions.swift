import Foundation

/// The macOS privacy permissions programs in a server's terminals get, as the server itself
/// reports them (`server.permissions`, feature `permissions.v1`). fugue-server is its own
/// responsible process, so its answer is the one its terminals get, whichever app started it.
/// Which app System Settings lists it as depends on the permission (`entries`). Linux and
/// Windows servers report `not_applicable`.
public struct ServerPermissionsDTO: Decodable, Equatable, Sendable {
    /// The app whose entry in a permission's System Settings list counts for the server.
    public struct Entry: Decodable, Equatable, Sendable {
        public var name: String?
        public var path: String?

        public init(name: String? = nil, path: String? = nil) {
            self.name = name
            self.path = path
        }
    }

    public struct Identity: Decodable, Equatable, Sendable {
        public var executable: String?
        public var bundle_path: String?
        public var bundle_id: String?
        public var bundle_name: String?
        public var responsible_path: String?
        public var responsible_is_self: Bool?

        public init(executable: String? = nil, bundle_path: String? = nil, bundle_id: String? = nil, bundle_name: String? = nil,
                    responsible_path: String? = nil, responsible_is_self: Bool? = nil) {
            self.executable = executable
            self.bundle_path = bundle_path
            self.bundle_id = bundle_id
            self.bundle_name = bundle_name
            self.responsible_path = responsible_path
            self.responsible_is_self = responsible_is_self
        }

        /// The app whose permissions the server's terminals use while the server was started the
        /// old way (by an app that kept responsibility): "Fugue" for
        /// `/Applications/Fugue.app/Contents/MacOS/Fugue`. Nil when the server answers for itself.
        public var borrowedFrom: String? {
            guard responsible_is_self == false, let path = responsible_path, !path.isEmpty else { return nil }
            var url = URL(fileURLWithPath: path)
            while url.path != "/" {
                if url.pathExtension == "app" { return url.deletingPathExtension().lastPathComponent }
                url.deleteLastPathComponent()
            }
            return URL(fileURLWithPath: path).lastPathComponent
        }
    }

    public var platform: String
    public var supported: Bool
    public var permissions: [String: String]
    public var identity: Identity?
    /// Kinds granted for programs started now that the server process itself only gets once it
    /// restarts (Screen Recording), `permissions.helper.v1`; nil from older servers.
    public var restart_required: [String]?
    /// The menu bar helper ("Fugue Server.app") that shows the server's prompts, when there is one.
    public var helper_path: String?
    /// Per kind, the app to switch on in System Settings; nil from a server that does not say
    /// (`entry(_:)` then works it out from where the server runs).
    public var entries: [String: Entry]?

    public init(platform: String, supported: Bool, permissions: [String: String], identity: Identity? = nil,
                restart_required: [String]? = nil, helper_path: String? = nil, entries: [String: Entry]? = nil) {
        self.platform = platform
        self.supported = supported
        self.permissions = permissions
        self.identity = identity
        self.restart_required = restart_required
        self.helper_path = helper_path
        self.entries = entries
    }

    public func status(_ kind: ServerPermissionKind) -> ServerPermissionStatus {
        permissions[kind.rawValue].flatMap(ServerPermissionStatus.init(rawValue:)) ?? (supported ? .unknown : .notApplicable)
    }

    /// Granted, but in effect only once Fugue Server restarts.
    public func needsRestart(_ kind: ServerPermissionKind) -> Bool {
        status(kind) == .granted && restart_required?.contains(kind.rawValue) == true
    }

    /// The app whose entry in `kind`'s System Settings list counts for the server. macOS does not
    /// file every permission under the same app (tccd's log, 2026-12-12, for fugue-server in
    /// `Fugue.app/Contents/Helpers/Fugue Server.app`): Accessibility goes to the bundle the server
    /// runs from ("Fugue Server"), Screen Recording and Full Disk Access to the outermost app
    /// around it ("Fugue"); switching "Fugue Server" on in those two lists changes nothing.
    /// Automation has no entry to switch on beforehand. Nil when the server runs from no bundle.
    ///
    /// The server's own `entries` when it sends them; for a server from before them (it runs
    /// until its next restart), the same rule on the path it reports.
    public func entry(_ kind: ServerPermissionKind) -> Entry? {
        if let entries {
            guard let entry = entries[kind.rawValue], entry.name?.isEmpty == false else { return nil }
            return entry
        }
        guard kind != .automation, let executable = identity?.executable else { return nil }
        // `…/X.app/Contents/MacOS/<program>`: X.app is the bundle the server runs from.
        let parts = executable.split(separator: "/").map(String.init)
        func isApp(_ name: String) -> Bool { name.count > 4 && name.hasSuffix(".app") }
        guard parts.count >= 4, parts[parts.count - 2] == "MacOS", parts[parts.count - 3] == "Contents",
              isApp(parts[parts.count - 4]) else { return nil }
        let own = parts.count - 4
        let at = kind == .accessibility ? own : (parts.firstIndex(where: isApp) ?? own)
        let name = at == own ? identity?.bundle_name : nil
        return Entry(name: name ?? String(parts[at].dropLast(4)), path: "/" + parts[...at].joined(separator: "/"))
    }

    /// The apps to switch on with the permissions each one covers, in the permissions' order
    /// ("Fugue Server": Accessibility; "Fugue": Screen Recording, Full Disk Access). Empty when
    /// the server runs from no bundle.
    public var entryGroups: [(name: String, kinds: [ServerPermissionKind])] {
        var groups: [(name: String, kinds: [ServerPermissionKind])] = []
        for kind in ServerPermissionKind.allCases {
            guard let name = entry(kind)?.name else { continue }
            if let at = groups.firstIndex(where: { $0.name == name }) {
                groups[at].kinds.append(kind)
            } else {
                groups.append((name, [kind]))
            }
        }
        return groups
    }

    /// The app to drag into `kind`'s System Settings list by hand when it is not listed there:
    /// the one its entry belongs to, else the bundle the server runs from or its helper. Nil for
    /// a server that runs from no bundle (a development build).
    public func appToAddByHand(_ kind: ServerPermissionKind) -> String? {
        [entry(kind)?.path, identity?.bundle_path, helper_path].lazy.compactMap { $0 }.first { !$0.isEmpty }
    }

    /// How many of the permissions that can be checked are granted, of how many.
    public var grantedCount: (granted: Int, checkable: Int) {
        let checkable = ServerPermissionKind.allCases.filter { [.granted, .denied].contains(status($0)) }
        return (checkable.filter { status($0) == .granted }.count, checkable.count)
    }
}

public enum ServerPermissionKind: String, CaseIterable, Sendable {
    case accessibility
    case screenRecording = "screen_recording"
    case fullDiskAccess = "full_disk_access"
    case automation

    /// English, the key of `SL`.
    public var title: String {
        switch self {
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen & System Audio Recording"
        case .fullDiskAccess: "Full Disk Access"
        case .automation: "Automation"
        }
    }

    public var detail: String {
        switch self {
        case .accessibility: "Lets programs in terminals control other apps, as desktop automation and computer-use agents do."
        case .screenRecording: "Lets programs in terminals capture the screen or the sound your Mac plays."
        case .fullDiskAccess: "Lets programs in terminals read protected folders such as Mail and Messages."
        case .automation: "Lets programs in terminals control other apps with AppleScript. macOS asks the first time a program tries."
        }
    }

    /// Whether macOS has a prompt for it (Accessibility, Screen Recording); the others are only
    /// switched on in System Settings.
    public var hasPrompt: Bool { self == .accessibility || self == .screenRecording }

    /// Whether its System Settings list takes an app dragged in (Automation lists the apps a
    /// program asked to control, nothing to add by hand).
    public var acceptsDraggedApp: Bool { self != .automation }

    /// The System Settings pane where it is switched on.
    public var settingsURL: URL {
        let anchor: String
        switch self {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .fullDiskAccess: anchor = "Privacy_AllFiles"
        case .automation: anchor = "Privacy_Automation"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?" + anchor)!
    }
}

public enum ServerPermissionStatus: String, Sendable {
    case granted
    /// Not granted (macOS does not tell a refusal from a question not asked yet).
    case denied
    /// macOS cannot say without trying (Automation).
    case unknown
    case notApplicable = "not_applicable"

    public var label: String {
        switch self {
        case .granted: "Granted"
        case .denied: "Not granted"
        case .unknown: "Asked when needed"
        case .notApplicable: "Not needed"
        }
    }
}

/// `server.permissions.request`'s answer.
public struct ServerPermissionRequestDTO: Decodable, Equatable, Sendable {
    public var kind: String
    public var status: String
    public var prompted: Bool
    public var opened_settings: Bool
    /// Who asked macOS: `helper` (the menu bar helper) or `server`; nil from older servers.
    public var via: String?
}
