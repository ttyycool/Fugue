import Foundation
import FugueControlProtocol

/// Validation errors for dedicated scheduler workspace preferences.
enum FeishuScheduleWorkspaceError: LocalizedError, Equatable, Sendable {
    case containsControlCharacters
    case nameTooLong(maxLength: Int)

    var errorDescription: String? {
        switch self {
        case .containsControlCharacters:
            return L("Workspace name cannot contain control characters.")
        case .nameTooLong(let maxLength):
            return L(format: "Workspace name must be at most %d characters.", maxLength)
        }
    }
}

/// Snapshot of the scheduler's remembered dedicated Fugue session and whether it is currently open.
struct FeishuScheduleDedicatedWorkspaceStatus: Equatable, Sendable {
    let rememberedID: UUID?
    let isOpen: Bool
    let liveName: String?

    var sessionID: String? {
        rememberedID.map { "session:" + $0.uuidString }
    }
}

/// Resolution logic for choosing or creating the dedicated scheduler workspace session.
@MainActor
enum FeishuScheduleWorkspaceResolver {
    enum Resolution {
        case reuseExisting(session: WorkspaceModel, matchedByName: Bool)
        case createNew(name: String)
    }

    static func findLiveSession(id: UUID?, in liveSessions: [WorkspaceModel]) -> WorkspaceModel? {
        guard let id else { return nil }
        return liveSessions.first { !$0.isClosed && $0.controlID == id }
    }

    static func findLiveSession(named targetName: String, in liveSessions: [WorkspaceModel]) -> WorkspaceModel? {
        let normalizedTarget = targetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTarget.isEmpty else { return nil }
        return liveSessions.first { session in
            !session.isClosed
                && session.workspaceName.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedTarget
        }
    }

    static func resolve(
        rememberedID: UUID?,
        workspaceName: String,
        liveSessions: [WorkspaceModel]
    ) -> Resolution {
        if let remembered = findLiveSession(id: rememberedID, in: liveSessions) {
            return .reuseExisting(session: remembered, matchedByName: false)
        }
        let effectiveName = FeishuBridgePreferences.normalizedScheduleWorkspaceName(workspaceName)
        if let named = findLiveSession(named: effectiveName, in: liveSessions) {
            return .reuseExisting(session: named, matchedByName: true)
        }
        return .createNew(name: effectiveName)
    }

    static func status(
        rememberedID: UUID?,
        liveSessions: [WorkspaceModel]
    ) -> FeishuScheduleDedicatedWorkspaceStatus {
        guard let rememberedID else {
            return FeishuScheduleDedicatedWorkspaceStatus(
                rememberedID: nil,
                isOpen: false,
                liveName: nil
            )
        }
        if let live = findLiveSession(id: rememberedID, in: liveSessions) {
            return FeishuScheduleDedicatedWorkspaceStatus(
                rememberedID: rememberedID,
                isOpen: true,
                liveName: live.workspaceName
            )
        }
        return FeishuScheduleDedicatedWorkspaceStatus(
            rememberedID: rememberedID,
            isOpen: false,
            liveName: nil
        )
    }
}
