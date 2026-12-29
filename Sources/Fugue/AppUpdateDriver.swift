import Foundation
import Sparkle

/// Custom non-modal `SPUUserDriver` that routes every Sparkle lifecycle callback into
/// `FugueAppUpdater`'s `@MainActor` state machine so updates render in Fugue's in-app
/// capsule notice (Build 2061 style) with zero native `NSAlert` modals.
final class FugueUpdateDriver: NSObject, SPUUserDriver {
    weak var owner: FugueAppUpdater?

    func show(_ request: SPUUpdatePermissionRequest) async -> SUUpdatePermissionResponse {
        SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false)
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidStartUserCheck(cancel: cancellation)
        }
    }

    func showUpdateFound(
        with appcastItem: SUAppcastItem,
        state: SPUUserUpdateState,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        let shortVersion = appcastItem.displayVersionString
        let buildVersion = appcastItem.versionString
        let summary = Self.plainTextSummary(from: appcastItem.itemDescription)
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidFindUpdate(
                version: shortVersion.isEmpty ? buildVersion : shortVersion,
                build: buildVersion,
                releaseSummary: summary,
                reply: reply
            )
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {
        // Capsule notice renders version + concise summary rather than an embedded HTML sheet.
    }

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidFindNoUpdate(acknowledgement: acknowledgement)
        }
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        let message = error.localizedDescription
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidFail(message: message, acknowledgement: acknowledgement)
        }
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidStartDownload(cancel: cancellation)
        }
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidReceiveExpectedLength(expectedContentLength)
        }
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidReceiveBytes(length)
        }
    }

    func showDownloadDidStartExtractingUpdate() {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidStartExtracting()
        }
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidUpdateExtraction(progress: progress)
        }
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidBecomeReadyToInstall(reply: reply)
        }
    }

    func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool,
        retryTerminatingApplication: @escaping () -> Void
    ) {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidStartInstalling()
        }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverRequestedFocus()
        }
    }

    func dismissUpdateInstallation() {
        DispatchQueue.main.async { [weak owner] in
            owner?.driverDidDismissInstallation()
        }
    }

    private static func plainTextSummary(from raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let stripped = raw
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }
        return String(stripped.prefix(120))
    }
}
