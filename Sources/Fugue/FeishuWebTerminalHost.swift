import Foundation

struct FeishuWebTerminalLink: Equatable, Sendable {
    var url: String
    var paneID: UUID
    var writable: Bool
    var expiresAt: Date
}

/// One-time links to a pane's live terminal, for the web terminal button of a Feishu card. They come
/// from fugue-server, which serves the page through its own relay.
@MainActor
final class FeishuWebTerminalHost {
    /// How long a read-only link of the owner's lives.
    static let defaultLinkLifetime: TimeInterval = 24 * 3600

    /// Whether the server hosts the pane's terminal.
    private let hostsPane: (UUID) -> Bool
    /// A one-time link from the server, or nil when it cannot make one.
    private let issue: (_ paneID: UUID, _ writable: Bool, _ workspace: Bool) -> FeishuWebTerminalLink?

    init(
        hostsPane: @escaping (UUID) -> Bool,
        issue: @escaping (_ paneID: UUID, _ writable: Bool, _ workspace: Bool) -> FeishuWebTerminalLink?
    ) {
        self.hostsPane = hostsPane
        self.issue = issue
    }

    /// How long a read-only link may live for someone other than the owner: a collaborator's never
    /// outlasts the grant that allowed it.
    static func viewLifetime(
        forCollaboratorGrant grant: FeishuCollaboratorGrant?,
        now: Date = Date()
    ) -> TimeInterval? {
        grant?.expiresAt.map { min(defaultLinkLifetime, $0.timeIntervalSince(now)) }
    }

    /// The card button asks for a link when pressed (`open_web_terminal`); a card never carries one,
    /// since it can be forwarded.
    func cardOptions(for paneID: UUID) -> (url: String?, enableCallback: Bool) {
        (nil, hostsPane(paneID))
    }

    /// `viewLifetime` is how long the grant of a collaborator who asked still runs: one that has
    /// just run out must not yield a link.
    func issueAccessLink(
        for paneID: UUID,
        writable: Bool,
        workspace: Bool,
        viewLifetime: TimeInterval? = nil
    ) -> FeishuWebTerminalLink? {
        guard hostsPane(paneID), viewLifetime.map({ $0 > 0 }) ?? true else { return nil }
        return issue(paneID, writable, writable && workspace)
    }

    func issueReadOnlyLink(for paneID: UUID, viewLifetime: TimeInterval? = nil) -> FeishuWebTerminalLink? {
        issueAccessLink(for: paneID, writable: false, workspace: false, viewLifetime: viewLifetime)
    }
}
