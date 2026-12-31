import Foundation
import FugueControlProtocol

/// A group chat bound to one tab (`/bind`): every message to the bot there goes to the tab's
/// terminal, whose output streams into the group. The binding is fugue-server's.
struct FeishuGroupBinding: Equatable, Sendable {
    var chatID: String
    var chatName: String
    var paneID: UUID
}

/// Where one terminal pane's Feishu topics open, set from the CLI (`fugue window new --feishu-chat`,
/// `fugue feishu route`). Each agent session in the pane gets its own topic in this group instead
/// of the default target; many panes may route to one group. The route outlives the agent running
/// in the pane, follows the pane across app restarts, and ends when the pane closes.
struct FeishuPaneRoute: Codable, Equatable, Sendable {
    var chatID: String
    var chatName: String
    /// The group's `chat_mode` when the route was set (`group` or `topic`), if Feishu reported it.
    var chatMode: String? = nil
    var paneID: UUID
    var routedAt: Date
}

/// Default Feishu group for new tabs created inside a workspace session (group).
/// Persisted on the session across app restarts via `SessionRestoreSnapshot.Session`.
struct FeishuGroupDefaultRoute: Codable, Equatable, Sendable {
    var chatID: String
    var chatName: String
    var chatMode: String? = nil

    var displayName: String {
        let trimmed = chatName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? chatID : trimmed
    }
}

/// What an earlier version of this app stored about the topics it streamed itself. Nothing here is
/// written any more: fugue-server takes it over once (`attachServerSync`,
/// `attachServerExitCacheIfNeeded`) and keeps the topics from then on.
enum FeishuTopicStore {
    static let bindingsDefaultsKey = "feishuBridgeTopicBindings"
    static let archivedBindingsBySessionDefaultsKey = "feishuBridgeArchivedTopicBindingsBySessionKey"
    static let archivedBindingsByPaneDefaultsKey = "feishuBridgeArchivedTopicBindingsByPaneID"
    static let exitedRootsDefaultsKey = "feishuBridgeExitedRootMessageIDs"
    static let groupBindingsDefaultsKey = "feishuBridgeGroupBindings"
    static let groupPrimaryBotDefaultsKey = "feishuBridgeGroupPrimaryBot"
    /// Names the folder of a suite's exit cache (tests, other profiles).
    static let exitCacheScopeIDDefaultsKey = "feishuBridgeExitCacheScopeID"

    /// Where the last screen of each topic's terminal was kept, one `<pane uuid>.txt` each.
    static func exitCacheDirectory(defaults: UserDefaults) -> URL {
        // Tests never read the user's own folder.
        if NSClassFromString("XCTestCase") == nil {
            let launchStateDirectory = try? FugueStateDirectory.launchRawPath(
                arguments: CommandLine.arguments,
                environment: ProcessInfo.processInfo.environment,
                infoDictionary: Bundle.main.infoDictionary
            )
            if let rawPath = launchStateDirectory,
               let directory = try? FugueStateDirectory.resolve(rawPath: rawPath, create: false) {
                return directory.appendingPathComponent("feishu-exit-cache", isDirectory: true)
            }
            if defaults === UserDefaults.standard {
                return FugueStateDirectory.effectiveHomeDirectoryURL()
                    .appendingPathComponent("Library/Application Support/Fugue/feishu-exit-cache", isDirectory: true)
            }
        }
        // Any other profile named its folder itself; without a name it never had one.
        let scope = defaults.string(forKey: exitCacheScopeIDDefaultsKey) ?? "none"
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("fugue-feishu-exit-cache-\(scope)", isDirectory: true)
    }
}
