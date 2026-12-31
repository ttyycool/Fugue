import AppKit
import Foundation
import FugueControlProtocol

/// `session.create`: a new session made on request, without depending on which window is key.
///
/// `fugue do session.new` runs the New Session menu action, which acts on the key (or main)
/// workspace window and opens a new window when there is none. A client in another app (Fugue
/// Deck) cannot rely on either: while it is frontmost Fugue has no key window, and it is told only
/// that the action ran, not what it made. `session.create` picks its window itself and answers
/// with the new session.
extension LocalControlRouter {
    /// Creates a session and returns it as `list` describes one (`session_id`, `label`,
    /// `active_window_id`, `windows`, and `host_id` on a remote host).
    ///
    /// - On this Mac (no `host_id`) the session joins the key or main workspace window's sessions,
    ///   else the frontmost, else the first open one, and a new window is opened only when no
    ///   window has a session on this Mac.
    /// - On a remote host it is made by that host. When `reply` is given and the host is
    ///   connected, the method returns nil and `reply` later gets the session once Fugue lists it;
    ///   otherwise (no `reply`, or a host still connecting, which is reconnected first) it returns
    ///   `accepted` with the host's state, and the session follows in `list`.
    ///
    /// `select` (default true) shows the new session in its window, as New Session does; a client
    /// that keeps Fugue's windows as they are passes false.
    func createSession(_ args: [String: Any], reply: ((Result<Any, Error>) -> Void)?) throws -> Any? {
        precondition(Thread.isMainThread)
        guard let delegate, !delegate.terminationPending else { throw LocalControlFailure("Fugue is closing") }
        let label = try Self.createLabel(args["label"])
        let select = (args["select"] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil } ?? true
        var cwd: String?
        if let raw = args["cwd"], !(raw is NSNull) {
            guard let text = raw as? String else { throw LocalControlFailure("bad_request: cwd must be a string") }
            cwd = text.isEmpty ? nil : text
        }
        if let raw = args["host_id"] as? String, !raw.isEmpty {
            return try createSessionOnHost(raw, label: label, cwd: cwd, select: select, reply: reply)
        }
        if let cwd {
            var directory: ObjCBool = false
            guard cwd.hasPrefix("/"), FileManager.default.fileExists(atPath: cwd, isDirectory: &directory), directory.boolValue else {
                throw LocalControlFailure("bad_request: cwd must be an existing absolute directory")
            }
        }
        return try MainActor.assumeIsolated { try createdSessionValue(createLocalSession(delegate, label: label, cwd: cwd, select: select)) }
    }

    private static func createLabel(_ value: Any?) throws -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let text = value as? String else { throw LocalControlFailure("bad_request: label must be a string") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.unicodeScalars.count <= 128,
              !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw LocalControlFailure("bad_request: label must be at most 128 printable characters")
        }
        return trimmed
    }

    /// The workspace windows in the order a new session looks for a home: key, main, then front to
    /// back, then the rest.
    @MainActor
    private func sessionWindows(_ delegate: AppDelegate) -> [WorkspaceWindow] {
        let open = delegate.windows.filter { !$0.model.isClosed }
        let context = delegate.windowContext()
        let ordered = (NSApp?.orderedWindows ?? []).compactMap { $0 as? WorkspaceWindow }
        var result: [WorkspaceWindow] = []
        for window in [context.key as? WorkspaceWindow, context.main as? WorkspaceWindow].compactMap({ $0 }) + ordered + open
        where open.contains(where: { $0 === window }) && !result.contains(where: { $0 === window }) {
            result.append(window)
        }
        return result
    }

    @MainActor
    private func createLocalSession(_ delegate: AppDelegate, label: String?, cwd: String?, select: Bool) throws -> WorkspaceModel {
        for window in sessionWindows(delegate) {
            // A session on this Mac in the window, so the new one is made on this Mac too (a remote
            // session would make it on its host).
            let candidates = [window.model] + window.model.sessionStore.sessions
            guard let anchor = candidates.first(where: { !$0.isClosed && $0.remoteHostID == nil && (try? admitted($0)) != nil }) else {
                continue
            }
            return anchor.createSession(name: label, cwd: cwd, startShell: true, select: select)
        }
        guard let window = delegate.createWorkspaceWindow(
            directory: cwd ?? delegate.defaultWindowDirectory(), workspaceName: label, focus: select) else {
            throw LocalControlFailure("unavailable: " + FugueServerRuntime.unavailableMessage)
        }
        return window.model
    }

    private func createSessionOnHost(
        _ raw: String, label: String?, cwd: String?, select: Bool,
        reply: ((Result<Any, Error>) -> Void)?
    ) throws -> Any? {
        let manager = remoteHosts ?? MainActor.assumeIsolated { RemoteHostManager.shared }
        return try MainActor.assumeIsolated { () throws -> Any? in
            let value = raw.hasPrefix("host:") ? String(raw.dropFirst(5)) : raw
            guard let hostID = UUID(uuidString: value),
                  let entry = manager.controlHostStates.first(where: { $0.record.id == hostID }) else {
                throw LocalControlFailure("not_found: no saved remote host " + raw)
            }
            let started = entry.state.isConnected && manager.createSession(on: hostID, label: label, cwd: cwd, select: select) { [weak self] result in
                guard let reply else { return }
                switch result {
                case .success(let sessionID):
                    guard let self, let model = self.delegate?.allLiveModels.first(where: { !$0.isClosed && $0.controlID == sessionID }) else {
                        reply(.success(["session_id": "session:" + sessionID.uuidString, "host_id": hostID.uuidString]))
                        return
                    }
                    reply(.success(self.createdSessionValue(model)))
                case .failure(let error):
                    reply(.failure(LocalControlFailure("conflict: the host did not make the session: " + error.localizedDescription)))
                }
            }
            if started {
                if reply != nil { return nil }
            } else {
                // As the section header's New Session button: reconnected first, with the session
                // made once the host is up.
                manager.createSessionOrReconnect(on: hostID, label: label, cwd: cwd)
            }
            let state = manager.controlHostStates.first(where: { $0.record.id == hostID })?.state ?? entry.state
            return ["accepted": true, "host_id": hostID.uuidString, "state": state.controlName]
        }
    }

    /// A session as `list` reports it.
    func createdSessionValue(_ model: WorkspaceModel) -> [String: Any] {
        let rows = locations.filter { $0.session == model.controlID }
        let active = rows.first { $0.tab.id == model.selectedTab } ?? rows.first
        var value: [String: Any] = [
            "session_id": "session:" + model.controlID.uuidString,
            "label": model.workspaceName,
            "active_window_id": (active.map { "window:" + $0.tab.id.uuidString } as Any?) ?? NSNull(),
            "windows": rows.map(window),
        ]
        value.merge(hostFields(model)) { _, new in new }
        return value
    }
}
