import XCTest
@testable import FugueServerSettingsKit

/// "System Permissions": the server's report and requests (`permissions.v1`), read through the
/// store from canned answers; nothing here asks macOS' TCC anything.
@MainActor
final class ServerPermissionsTests: XCTestCase {
    override func tearDown() {
        ServerSettingsLocalization.language = .english
        super.tearDown()
    }

    func testTheReportIsReadWithTheServerPageAndARequestReadsItAgain() async throws {
        let (store, transport) = SettingsFixtures.store()
        await store.start()
        let report = try XCTUnwrap(store.permissions)
        XCTAssertEqual(report.status(.accessibility), .granted)
        XCTAssertEqual(report.status(.screenRecording), .denied)
        XCTAssertEqual(report.status(.automation), .unknown)
        XCTAssertEqual(report.grantedCount.granted, 1)
        XCTAssertEqual(report.grantedCount.checkable, 3)
        XCTAssertNil(report.identity?.borrowedFrom, "the fixture's server answers for itself")

        let reads = transport.count("server.permissions")
        let requested = await store.requestPermission(.screenRecording)
        XCTAssertTrue(requested)
        XCTAssertEqual(transport.lastParams("server.permissions.request")?["kind"] as? String, "screen_recording")
        XCTAssertEqual(transport.count("server.permissions"), reads + 1, "read again after the request")
        XCTAssertNil(store.requestingPermission)
        store.stop()
    }

    func testAnOlderServerIsNotAskedAndAFailedRequestSaysWhy() async throws {
        let (older, transport) = SettingsFixtures.store(features: [])
        await older.start()
        XCTAssertNil(older.permissions)
        XCTAssertEqual(transport.count("server.permissions"), 0)
        let olderAsked = await older.requestPermission(.accessibility)
        XCTAssertFalse(olderAsked)
        XCTAssertEqual(transport.count("server.permissions.request"), 0)
        older.stop()

        let (store, refusing) = SettingsFixtures.store()
        refusing.replies["server.permissions.request"] = nil
        await store.start()
        let refused = await store.requestPermission(.accessibility)
        XCTAssertFalse(refused)
        XCTAssertNotNil(store.errors[.server])
        store.stop()
    }

    /// A server on this Mac from before `permissions.helper.v1` prompts itself, which macOS never
    /// shows for a background process: the menu bar helper is asked here, the server still opens
    /// the pane. Kinds without a prompt and granted ones ask the helper nothing.
    func testAnOlderServerOnThisMacHasTheHelperPrompt() async throws {
        var asked: [FugueServerHelper.PermissionRequest] = []
        let (store, transport) = SettingsFixtures.store(askLocalHelper: { asked.append($0); return true })
        await store.start()
        XCTAssertFalse(store.supports(ServerSettingsFeature.permissionsHelper))

        let requested = await store.requestPermission(.screenRecording)
        XCTAssertTrue(requested)
        XCTAssertEqual(asked, [.init(kind: .screenRecording, openSettings: false)], "the server opens the pane")
        XCTAssertEqual(transport.lastParams("server.permissions.request")?["kind"] as? String, "screen_recording")

        await store.requestPermission(.accessibility)
        await store.requestPermission(.fullDiskAccess)
        XCTAssertEqual(asked.count, 1, "Accessibility is granted; Full Disk Access has no prompt")
        XCTAssertEqual(transport.count("server.permissions.request"), 3)
        store.stop()
    }

    /// A server with `permissions.helper.v1` has the helper prompt itself; a remote server's
    /// prompts are on its own Mac, where this Mac's helper cannot help.
    func testAServerThatRelaysAndARemoteServerAreLeftToThemselves() async throws {
        var asked: [FugueServerHelper.PermissionRequest] = []
        let (relaying, transport) = SettingsFixtures.store(
            features: SettingsFixtures.allFeatures + [ServerSettingsFeature.permissionsHelper],
            askLocalHelper: { asked.append($0); return true })
        transport.replies["server.permissions.request"] = ["kind": "screen_recording", "status": "denied", "prompted": true,
                                                           "opened_settings": true, "via": "helper"]
        await relaying.start()
        let requested = await relaying.requestPermission(.screenRecording)
        XCTAssertTrue(requested)
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(transport.count("server.permissions.request"), 1)
        relaying.stop()

        let (remote, remoteTransport) = SettingsFixtures.store(askLocalHelper: { asked.append($0); return true })
        remoteTransport.local = false
        await remote.start()
        await remote.requestPermission(.screenRecording)
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(remoteTransport.count("server.permissions.request"), 1)
        remote.stop()
    }

    /// `restart_required` and the app to drag in by hand, from a `permissions.helper.v1` report;
    /// an older report has neither.
    func testARestartPendingGrantAndTheAppToDragIn() throws {
        let data = Data(#"{"platform":"macos","supported":true,"permissions":{"accessibility":"denied","screen_recording":"granted","full_disk_access":"denied","automation":"unknown"},"restart_required":["screen_recording"],"helper_path":"/A/Fugue.app/Contents/Helpers/Fugue Server.app","identity":{"bundle_path":"/A/Fugue.app/Contents/Helpers/Fugue Server.app","responsible_is_self":true}}"#.utf8)
        let report = try JSONDecoder().decode(ServerPermissionsDTO.self, from: data)
        XCTAssertTrue(report.needsRestart(.screenRecording))
        XCTAssertFalse(report.needsRestart(.accessibility), "not granted at all")
        XCTAssertEqual(report.appToAddByHand(.accessibility), "/A/Fugue.app/Contents/Helpers/Fugue Server.app")
        XCTAssertEqual(report.grantedCount.granted, 1)

        let older = ServerPermissionsDTO(platform: "macos", supported: true, permissions: ["screen_recording": "granted"])
        XCTAssertFalse(older.needsRestart(.screenRecording))
        XCTAssertNil(older.appToAddByHand(.accessibility), "a development server runs from no bundle")
        XCTAssertEqual(ServerPermissionsDTO(platform: "macos", supported: true, permissions: [:], helper_path: "/H.app").appToAddByHand(.screenRecording), "/H.app")
        XCTAssertEqual(ServerPermissionKind.allCases.filter(\.acceptsDraggedApp), [.accessibility, .screenRecording, .fullDiskAccess])
    }

    /// macOS files Screen Recording and Full Disk Access under the app Fugue Server sits in
    /// ("Fugue"), Accessibility under "Fugue Server" (tccd's log, 2026-12-12): the report names
    /// the app per permission, and the section says which one to switch on where.
    func testEachPermissionNamesTheAppSystemSettingsListsItUnder() throws {
        let nested = "/Applications/Fugue.app/Contents/Helpers/Fugue Server.app"
        let data = Data(#"{"platform":"macos","supported":true,"permissions":{"accessibility":"granted","screen_recording":"denied","full_disk_access":"denied","automation":"unknown"},"identity":{"executable":"\#(nested)/Contents/MacOS/fugue-server","bundle_path":"\#(nested)","bundle_name":"Fugue Server","responsible_is_self":true},"entries":{"accessibility":{"name":"Fugue Server","path":"\#(nested)"},"screen_recording":{"name":"Fugue","path":"/Applications/Fugue.app"},"full_disk_access":{"name":"Fugue","path":"/Applications/Fugue.app"}}}"#.utf8)
        let report = try JSONDecoder().decode(ServerPermissionsDTO.self, from: data)
        XCTAssertEqual(report.entry(.accessibility)?.name, "Fugue Server")
        XCTAssertEqual(report.entry(.screenRecording), .init(name: "Fugue", path: "/Applications/Fugue.app"))
        XCTAssertNil(report.entry(.automation), "nothing to switch on beforehand")
        XCTAssertEqual(report.entryGroups.map(\.name), ["Fugue Server", "Fugue"])
        XCTAssertEqual(report.entryGroups.map(\.kinds), [[.accessibility], [.screenRecording, .fullDiskAccess]])
        XCTAssertEqual(report.appToAddByHand(.screenRecording), "/Applications/Fugue.app")
        XCTAssertEqual(report.appToAddByHand(.fullDiskAccess), "/Applications/Fugue.app")
        XCTAssertEqual(report.appToAddByHand(.accessibility), nested)

        // A server from before `entries` (it runs until it restarts): the same answer, from the
        // path it reports.
        var older = report
        older.entries = nil
        XCTAssertEqual(older.entry(.accessibility), .init(name: "Fugue Server", path: nested))
        XCTAssertEqual(older.entry(.screenRecording), .init(name: "Fugue", path: "/Applications/Fugue.app"))
        XCTAssertEqual(older.entry(.fullDiskAccess)?.name, "Fugue")
        XCTAssertNil(older.entry(.automation))
        // A server bundle on its own is listed under its own name everywhere; a development
        // build, or a tool that merely lies inside an app, under none.
        let alone = ServerPermissionsDTO(platform: "macos", supported: true, permissions: [:],
                                         identity: .init(executable: "/Applications/Fugue Server.app/Contents/MacOS/fugue-server", bundle_name: "Fugue Server"))
        XCTAssertEqual(alone.entryGroups.map(\.name), ["Fugue Server"])
        XCTAssertEqual(alone.entryGroups.first?.kinds, [.accessibility, .screenRecording, .fullDiskAccess])
        for executable in ["/repo/server/target/debug/fugue-server", "/Applications/Fugue.app/Contents/Resources/bin/fugue-server"] {
            let none = ServerPermissionsDTO(platform: "macos", supported: true, permissions: [:], identity: .init(executable: executable))
            XCTAssertTrue(none.entryGroups.isEmpty, executable)
        }
        // A server that names its entries and names none (it runs from no bundle) is believed.
        var unnamed = report
        unnamed.entries = [:]
        XCTAssertNil(unnamed.entry(.screenRecording))

        // The section: which app where; the row of a permission still missing names its app.
        let hint = ServerPermissionsSection.entriesHint(report)
        XCTAssertTrue(hint.hasSuffix("Turn on “Fugue Server” under Accessibility; “Fugue” under Screen & System Audio Recording, Full Disk Access."), hint)
        XCTAssertFalse(hint.contains("can be removed"), "the “Fugue” entry is the one in use for two of the lists")
        XCTAssertTrue(ServerPermissionsSection.entriesHint(alone).hasSuffix("Turn on “Fugue Server” in each list; macOS asks for it once."))
        XCTAssertTrue(ServerPermissionsSection.entriesHint(nil).contains("“Fugue Server”"))
        XCTAssertTrue(ServerPermissionsSection.detail(.screenRecording, report: report).hasSuffix("Listed as “Fugue” in System Settings."))
        XCTAssertEqual(ServerPermissionsSection.detail(.accessibility, report: report), ServerPermissionKind.accessibility.detail, "granted: nothing to look for")
        XCTAssertEqual(ServerPermissionsSection.detail(.automation, report: report), ServerPermissionKind.automation.detail)

        ServerSettingsLocalization.language = .simplifiedChinese
        let chinese = ServerPermissionsSection.entriesHint(report)
        XCTAssertTrue(chinese.hasSuffix("请打开辅助功能里的“Fugue Server”；屏幕与系统音频录制、完全磁盘访问权限里的“Fugue”。"), chinese)
        XCTAssertTrue(ServerPermissionsSection.entriesHint(alone).hasSuffix("请在每个列表中打开“Fugue Server”，macOS 只需授权一次。"))
        XCTAssertTrue(ServerPermissionsSection.detail(.fullDiskAccess, report: report).hasSuffix("在系统设置的列表中名为“Fugue”。"))
    }

    /// What the helper is asked, as fugue-server starts it (`--request-permission KIND
    /// [--open-settings]`) and as a copy hands it to a running helper (the notification).
    func testTheHelpersRequestFromArgumentsAndNotification() throws {
        let argv = ["/x/FugueServerHelper", "--request-permission", "screen_recording", "--open-settings"]
        let request = try XCTUnwrap(FugueServerHelper.PermissionRequest(arguments: argv))
        XCTAssertEqual(request, .init(kind: .screenRecording, openSettings: true))
        XCTAssertEqual(FugueServerHelper.PermissionRequest(userInfo: request.userInfo), request)
        XCTAssertEqual(FugueServerHelper.PermissionRequest(arguments: ["x"] + request.arguments), request)
        let quiet = FugueServerHelper.PermissionRequest(arguments: ["x", "--request-permission", "accessibility"])
        XCTAssertEqual(quiet, .init(kind: .accessibility, openSettings: false))
        XCTAssertEqual(FugueServerHelper.PermissionRequest(userInfo: quiet?.userInfo), quiet)
        XCTAssertNil(FugueServerHelper.PermissionRequest(arguments: ["x", "--request-permission", "camera"]))
        XCTAssertNil(FugueServerHelper.PermissionRequest(arguments: ["x", "--request-permission"]))
        XCTAssertNil(FugueServerHelper.PermissionRequest(userInfo: ["kind": "nope"]))
        XCTAssertNil(FugueServerHelper.PermissionRequest(userInfo: nil))
        // Outside an app bundle (here: a test) nothing is started.
        XCTAssertFalse(FugueServerHelper.requestPermission(request))
    }

    func testLinuxAndWindowsServersNeedNone() throws {
        let data = Data(#"{"platform":"linux","supported":false,"permissions":{"accessibility":"not_applicable","screen_recording":"not_applicable","full_disk_access":"not_applicable","automation":"not_applicable"},"identity":null}"#.utf8)
        let report = try JSONDecoder().decode(ServerPermissionsDTO.self, from: data)
        XCTAssertFalse(report.supported)
        for kind in ServerPermissionKind.allCases { XCTAssertEqual(report.status(kind), .notApplicable) }
        XCTAssertNil(report.identity)
    }

    func testAServerStartedTheOldWayNamesTheAppItBorrowsFrom() {
        var identity = ServerPermissionsDTO.Identity(responsible_path: "/Applications/Fugue.app/Contents/MacOS/Fugue", responsible_is_self: false)
        XCTAssertEqual(identity.borrowedFrom, "Fugue")
        identity.responsible_is_self = true
        XCTAssertNil(identity.borrowedFrom)
        XCTAssertEqual(ServerPermissionsDTO.Identity(responsible_path: "/usr/local/bin/tool", responsible_is_self: false).borrowedFrom, "tool")
    }

    func testEveryKindHasItsPaneAndChineseWording() {
        ServerSettingsLocalization.language = .simplifiedChinese
        for kind in ServerPermissionKind.allCases {
            XCTAssertTrue(kind.settingsURL.absoluteString.hasPrefix("x-apple.systempreferences:com.apple.preference.security?Privacy_"))
            XCTAssertNotEqual(SL(kind.title), kind.title, kind.title)
            XCTAssertNotEqual(SL(kind.detail), kind.detail, kind.detail)
        }
        for status in [ServerPermissionStatus.granted, .denied, .unknown, .notApplicable] {
            XCTAssertNotEqual(SL(status.label), status.label)
        }
        XCTAssertEqual(SL("System Permissions"), "系统权限")
        XCTAssertEqual(SL("Open System Settings"), "打开系统设置")
        XCTAssertEqual(SL("Show in Finder"), "在访达中显示")
        XCTAssertNotEqual(SL(ServerPermissionsSection.restartLabel), ServerPermissionsSection.restartLabel)
        XCTAssertNotEqual(SL(ServerPermissionsSection.dragHint), ServerPermissionsSection.dragHint)
        XCTAssertNotEqual(SL(ServerPermissionsSection.staleEntryHint), ServerPermissionsSection.staleEntryHint)
    }
}
