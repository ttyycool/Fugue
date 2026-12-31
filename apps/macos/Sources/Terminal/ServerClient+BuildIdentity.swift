import Foundation
import FugueServerSettingsKit

/// The running server's build against the install this Terminal belongs to (`ServerFreshness`).
extension ServerInfoDTO {
    var reportsBuildIdentity: Bool {
        features?.contains(FugueServerSettingsKit.ServerInfoDTO.buildIdentityFeature) == true
    }

    var buildIdentity: ServerBuildIdentity { ServerBuildIdentity(build: build, revision: revision, executable: executable) }

    /// How this server relates to the install at `app` (the one this process runs from).
    func freshness(against app: URL? = FugueInstall.fugueApp()) -> ServerFreshness {
        ServerFreshness.evaluate(running: buildIdentity, reportsIdentity: reportsBuildIdentity,
                                 installed: app.flatMap(FugueInstall.installedServer(in:)))
    }
}
