import AppKit
import CTerminal
import XCTest
@testable import Fugue
import FugueTestDefaults

final class NotificationTests:XCTestCase {
    private var originalShell:String?
    override func setUp(){super.setUp();_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited);originalShell=ProcessInfo.processInfo.environment["SHELL"];setenv("SHELL","/bin/sh",1)}
    override func tearDown(){if let originalShell{setenv("SHELL",originalShell,1)}else{unsetenv("SHELL")};super.tearDown()}
    private func report(_ pane:TerminalPane,_ state:String,_ id:String="task"){
        let idPart = id.isEmpty ? "" : ":id=\(id)"
        feed(pane,"\u{1b}]7501;state=\(state)\(idPart):app=probe:msg=TG9jYWwgdGFzaw\u{7}")
    }
    func testDefaultsMatchRetainedSourceAndPoliciesRemainIndependent()throws {
        struct Reference:Decodable{let notificationDefaults:NotificationPreferences}
        let url=try XCTUnwrap(Bundle.module.url(forResource:"reference-notifications-1696",withExtension:"json",subdirectory:"Fixtures"))
        XCTAssertEqual(try JSONDecoder().decode(Reference.self,from:Data(contentsOf:url)).notificationDefaults,.standard)
        XCTAssertEqual(NotificationPosition.allCases.count,6)
        XCTAssertEqual(NotificationPreferences.standard[.working].summary,"Tabs")
        XCTAssertEqual(NotificationPreferences.standard[.blocked].summary,"Tabs, Notifications, Dock Badge, Sound")
    }
    func testOSC9And777UseVTCallbacksAcrossFragmentsAndNeverReadBorrowedBytesLater()throws {
        let pane=try TerminalPane(cwd:"/tmp",shell:"/bin/sh");defer{pane.close()}
        var notices:[TerminalNotification]=[];pane.onNotification={notices.append($0)}
        for part in ["\u{1b}]9;Hel","lo 你好","\u{7}"]{feed(pane,part)}
        feed(pane,"\u{1b}]777;notify;Build;Complete;with semicolon\u{1b}\\")
        XCTAssertEqual(notices.map(\.title),["","Build"]);XCTAssertEqual(notices.map(\.body),["Hello 你好","Complete;with semicolon"])
        feed(pane,"\u{1b}]9;4;1;50\u{7}");feed(pane,"\u{1b}]9;cancel\u{18}")
        XCTAssertEqual(notices.count,2)
        pane.close();feed(pane,"\u{1b}]9;late\u{7}");XCTAssertEqual(notices.count,2)
    }
    func testPreferencesSynchronizeAndClosedModelsRejectWrites()throws {
        let name=TestDefaults.name("fugue-notification-"+UUID().uuidString),defaults=TestDefaults.suite(name)!;defer{defaults.removeTestSuite(named: name)}
        let first=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false),second=WorkspaceModel(cwd:"/tmp",defaults:defaults,startShell:false)
        defer{first.closeAll();second.closeAll()}
        var prefs=first.notifications;prefs.position = .topLeft;prefs.terminalNotifications=false;prefs[.blocked].tabs=false;first.notifications=prefs
        RunLoop.current.run(until:Date().addingTimeInterval(0.05));XCTAssertEqual(second.notifications,prefs);XCTAssertEqual(NotificationPreferences.load(defaults),prefs)
        let before=defaults.data(forKey:"notifications");first.closeAll();first.notifications = .standard;XCTAssertEqual(defaults.data(forKey:"notifications"),before)
    }
    func testOwnedWorkspaceRoutesTerminalEventsAndOffSwitchBlocksRequests()throws {
        let name=TestDefaults.name("fugue-notification-route-"+UUID().uuidString),defaults=TestDefaults.suite(name)!;defer{defaults.removeTestSuite(named: name)}
        let model=WorkspaceModel(cwd:"/tmp",defaults:defaults);defer{model.closeAll()};let pane=try XCTUnwrap(model.focusedPane)
        var requests:[TerminalNotification]=[];model.onSystemNotification={requests.append($0)}
        feed(pane,"\u{1b}]777;notify;Build;Done\u{7}")
        XCTAssertEqual(requests.last?.pane,pane.id);XCTAssertEqual(requests.last?.title,"Build");XCTAssertEqual(model.notificationRequestCount,1)
        model.notifications.terminalNotifications=false;feed(pane,"\u{1b}]9;disabled\u{7}");XCTAssertEqual(requests.count,1)
        model.closeAll();feed(pane,"\u{1b}]9;closed\u{7}");XCTAssertEqual(requests.count,1)
    }
    func testStatusTransitionsBadgeSoundAndTabPolicyDoNotRepeatProgress()throws {
        let name=TestDefaults.name("fugue-status-route-"+UUID().uuidString),defaults=TestDefaults.suite(name)!;defer{defaults.removeTestSuite(named: name)}
        let model=WorkspaceModel(cwd:"/tmp",defaults:defaults);defer{model.closeAll()};let pane=try XCTUnwrap(model.focusedPane)
        var requests=0,sounds=0;model.onSystemNotification={_ in requests+=1};model.onProgramSound={_ in sounds+=1}
        report(pane,"working");XCTAssertEqual(requests,0);XCTAssertEqual(model.activityDockBadgeCount,0)
        report(pane,"blocked");XCTAssertEqual(requests,1);XCTAssertEqual(sounds,1);XCTAssertEqual(model.activityDockBadgeCount,1)
        report(pane,"blocked");XCTAssertEqual(requests,1);XCTAssertEqual(sounds,1)
        var prefs=model.notifications;prefs[.blocked].tabs=false;prefs[.blocked].dockBadge=false;model.notifications=prefs
        XCTAssertNil(pane.tabAttention);XCTAssertNotNil(pane.attention);XCTAssertEqual(model.activityDockBadgeCount,0)
        model.notifications.showSystemNotifications=false;model.notifications.playSounds=false
        report(pane,"done");XCTAssertEqual(requests,1);XCTAssertEqual(sounds,1)
        model.closeAll();XCTAssertEqual(model.activityDockBadgeCount,0)
    }
    func testActivityProjectsEachRecordOrAggregatedTabsAndRespectsIdle()throws {
        let pane=try TerminalPane(cwd:"/tmp",shell:"/bin/sh");defer{pane.close()}
        report(pane,"idle","idle");report(pane,"working","work")
        let tab=WorkspaceTab(layout:.terminal(pane.id),focused:pane.id),panes=[pane.id:pane]
        var prefs=NotificationPreferences.standard
        XCTAssertEqual(WorkspaceActivityProjection.entries(tabs:[tab],panes:panes,preferences:prefs).count,2)
        prefs.includeIdleProcesses=false;XCTAssertEqual(WorkspaceActivityProjection.entries(tabs:[tab],panes:panes,preferences:prefs).count,1)
        prefs.includeIdleProcesses=true;prefs.showProcessesInActivity=false;XCTAssertEqual(WorkspaceActivityProjection.entries(tabs:[tab],panes:panes,preferences:prefs).count,1)
        pane.close();XCTAssertTrue(WorkspaceActivityProjection.entries(tabs:[tab],panes:panes,preferences:prefs).isEmpty)
    }
    func testPolicySubpageHistoryBackForwardAndSearchShareTheNativeRoute()throws {
        let nav=SettingsNavigation();nav.select(.notifications);nav.selectActivity(.blocked)
        XCTAssertEqual(nav.title,"Blocked");XCTAssertEqual(nav.page,.notifications)
        nav.back();XCTAssertEqual(nav.title,"Notifications");nav.forward();XCTAssertEqual(nav.title,"Blocked")
        nav.query="osc 777";XCTAssertEqual(nav.results.first?.id,"terminal-notifications")
        nav.select(.notifications,target:"terminal-notifications");XCTAssertNil(nav.route.activity);XCTAssertFalse(nav.canGoForward)
    }
    func testDisabledStateRetainsDataAndIndividualEffectsWhileSuppressingEveryProjection()throws {
        let name=TestDefaults.name("fugue-disabled-state-"+UUID().uuidString),defaults=TestDefaults.suite(name)!;defer{defaults.removeTestSuite(named: name)}
        let model=WorkspaceModel(cwd:"/tmp",defaults:defaults);defer{model.closeAll()};let pane=try XCTUnwrap(model.focusedPane)
        var requests=0,sounds:[ProgramActivitySound]=[];model.onSystemNotification={_ in requests+=1};model.onProgramSound={sounds.append($0)}
        model.notifications[.blocked].enabled=false
        report(pane,"blocked")
        XCTAssertEqual(requests,0);XCTAssertTrue(sounds.isEmpty);XCTAssertEqual(model.activityDockBadgeCount,0)
        XCTAssertNil(pane.attention);XCTAssertNil(pane.tabAttention);XCTAssertEqual(pane.statuses.count,1)
        XCTAssertTrue(WorkspaceActivityProjection.entries(tabs:model.tabs,panes:model.panes,preferences:model.notifications).isEmpty)
        model.notifications[.blocked].enabled=true
        XCTAssertEqual(model.activityDockBadgeCount,1);XCTAssertEqual(pane.tabAttention?.state,3)
        XCTAssertEqual(WorkspaceActivityProjection.entries(tabs:model.tabs,panes:model.panes,preferences:model.notifications).count,1)
        XCTAssertEqual(requests,0,"Re-enabling presentation must not replay old events")
        model.notifications[.blocked].soundChoice = .ready
        report(pane,"working");report(pane,"blocked")
        XCTAssertEqual(sounds,[.ready]);XCTAssertEqual(requests,1)
    }
    func testLegacyPolicyMigrationSoundDefaultsAndOverrideRoundTrip()throws {
        var object=NotificationPreferences.standard.jsonObject
        var policies=try XCTUnwrap(object["policies"]as?[String:[String:Any]])
        for key in policies.keys{policies[key]?.removeValue(forKey:"enabled");policies[key]?.removeValue(forKey:"soundChoice")}
        object["policies"]=policies
        var migrated=try JSONDecoder().decode(NotificationPreferences.self,from:JSONSerialization.data(withJSONObject:object))
        XCTAssertEqual(migrated,.standard)
        XCTAssertEqual(ProgramActivityState.allCases.map{migrated.selectedSound($0)},[.loading,.attention,.error,.success])
        migrated[.working].soundChoice = .tap;migrated[.done].enabled=false
        XCTAssertEqual(try JSONDecoder().decode(NotificationPreferences.self,from:JSONEncoder().encode(migrated)),migrated)
        XCTAssertEqual(migrated[.done].summary,"Disabled")
    }
    func testEverySoundChoiceLoadsThroughThePackagedNativeDecoder()throws {
        for choice in ProgramActivitySound.allCases {
            let url=try XCTUnwrap(ProgramActivityAudio.soundURL(for:choice))
            XCTAssertNotNil(NSSound(contentsOf:url,byReference:false),choice.label)
        }
    }

    func testRestoredPaneSuppressesStaleDoneUntilSustainedWorkOrUserInput() throws {
        let name = TestDefaults.name("fugue-restore-done-" + UUID().uuidString)
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removeTestSuite(named: name) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        var requests = 0
        var sounds: [ProgramActivitySound] = []
        model.onSystemNotification = { _ in requests += 1 }
        model.onProgramSound = { sounds.append($0) }

        let record = SessionRestoreSnapshot.Session(name: "Restored", cwd: "/tmp", tabs: [
            .init(label: "AgentA", layout: .pane(.init(cwd: "/tmp", label: nil, agent: .init(agent: "agy", sessionID: "123e4567-e89b-42d3-a456-426614174000"))), floating: [], focusedPane: 0),
            .init(label: "AgentB", layout: .pane(.init(cwd: "/tmp", label: nil, agent: .init(agent: "claude", sessionID: "223e4567-e89b-42d3-a456-426614174000"))), floating: [], focusedPane: 0)
        ], selectedTab: 0)
        XCTAssertEqual(model.restore(record), 2)
        let paneA = try XCTUnwrap(model.panes[model.tabs[0].focused])
        let paneB = try XCTUnwrap(model.panes[model.tabs[1].focused])
        paneA.detachPTYReadForTesting()
        paneB.detachPTYReadForTesting()
        XCTAssertTrue(paneA.restoredOnLaunch)
        XCTAssertTrue(paneB.restoredOnLaunch)

        // Non-user protocol/focus replies must not clear restore suppression.
        paneA.send(Data("\u{1b}[I".utf8), userInitiated: false)
        XCTAssertTrue(paneA.restoredOnLaunch)

        // Immediate `done` on restore downgrades to `idle`: no sound, no notification, no dock badge.
        report(paneA, "done", "")
        XCTAssertEqual(paneA.statuses[""]?.state, 0)
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(sounds.isEmpty)
        XCTAssertEqual(model.activityDockBadgeCount, 0)

        // Brief hydration `working` -> `done` shorter than threshold is also downgraded to `idle`.
        paneA.restoredDoneMinimumWorkingDuration = 0.12
        report(paneA, "working", "")
        report(paneA, "done", "")
        XCTAssertEqual(paneA.statuses[""]?.state, 0)
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(sounds.isEmpty)

        // Genuine sustained `working` -> `done` (e.g. a daemon task still running across restart) alerts normally.
        report(paneA, "working", "")
        RunLoop.main.run(until: Date().addingTimeInterval(0.16))
        report(paneA, "done", "")
        XCTAssertEqual(paneA.statuses[""]?.state, 2)
        XCTAssertFalse(paneA.restoredOnLaunch)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(sounds, [.success])

        // On paneB, genuine user input immediately lifts restore suppression so even a fast `done` alerts.
        paneB.send(Data("hello\r".utf8))
        XCTAssertFalse(paneB.restoredOnLaunch)
        report(paneB, "done", "")
        XCTAssertEqual(paneB.statuses[""]?.state, 2)
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(sounds, [.success, .success])
    }

    func testTransientStartupBlockedBlipCancelsSoundAndNotificationWhenSettled() throws {
        let name = TestDefaults.name("fugue-blip-settle-" + UUID().uuidString)
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removeTestSuite(named: name) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults)
        defer { model.closeAll() }
        let pane = try XCTUnwrap(model.focusedPane)
        pane.detachPTYReadForTesting()
        model.statusAlertSettleDelay = 0.08

        var requests = 0
        var sounds: [ProgramActivitySound] = []
        model.onSystemNotification = { _ in requests += 1 }
        model.onProgramSound = { sounds.append($0) }

        // Exact startup sequence emitted by `agy`: `blocked:kind=auth` followed ~20ms later by `idle`.
        feed(pane, "\u{1b}]7501;state=blocked:kind=auth:app=antigravity:msg=U2lnbiBpbiByZXF1aXJlZA==\u{7}")
        XCTAssertEqual(pane.statuses[""]?.state, 3)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        feed(pane, "\u{1b}]7501;state=idle:app=antigravity\u{7}")
        // Wait well past the settle delay: an uncancelled blip alert would have fired by now.
        RunLoop.main.run(until: Date().addingTimeInterval(0.14))
        XCTAssertEqual(pane.statuses[""]?.state, 0, "The pane's shell must not change its statuses mid-test")
        XCTAssertEqual(requests, 0, "Transient auth blip that settles to idle must not notify")
        XCTAssertTrue(sounds.isEmpty, "Transient auth blip that settles to idle must not play sound")

        // A genuine sustained `blocked` state still notifies and chimes once settled.
        feed(pane, "\u{1b}]7501;state=blocked:kind=permission:app=antigravity:msg=QXBwbHk/\u{7}")
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(pollUntil(timeout: 2) { requests > 0 }, "A sustained blocked state must notify once settled")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(pane.statuses[""]?.state, 3)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(sounds, [.attention])
    }

    func testRestoredPaneUsesLongerSettleDelayAndMutingCancelsPendingAlert() throws {
        let name = TestDefaults.name("fugue-restore-settle-" + UUID().uuidString)
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removeTestSuite(named: name) }
        let model = WorkspaceModel(cwd: "/tmp", defaults: defaults, startShell: false)
        defer { model.closeAll() }
        model.statusAlertSettleDelay = 0.03
        model.restoredStatusAlertSettleDelay = 0.16

        var requests = 0
        var sounds: [ProgramActivitySound] = []
        model.onSystemNotification = { _ in requests += 1 }
        model.onProgramSound = { sounds.append($0) }

        let record = SessionRestoreSnapshot.Session(name: "Restored", cwd: "/tmp", tabs: [
            .init(label: nil, layout: .pane(.init(cwd: "/tmp", label: nil, agent: .init(agent: "agy", sessionID: "323e4567-e89b-42d3-a456-426614174000"))), floating: [], focusedPane: 0)
        ], selectedTab: 0)
        XCTAssertEqual(model.restore(record), 1)
        let tabID = try XCTUnwrap(model.tabs.first?.id)
        let pane = try XCTUnwrap(model.focusedPane)
        pane.detachPTYReadForTesting()

        // Wait past normal 30ms delay (60ms) while still inside restored 160ms settle window, then clear to idle.
        feed(pane, "\u{1b}]7501;state=blocked:kind=auth:app=antigravity:msg=U2lnbiBpbiByZXF1aXJlZA==\u{7}")
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(sounds.isEmpty)
        feed(pane, "\u{1b}]7501;state=idle:app=antigravity\u{7}")
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(sounds.isEmpty)

        // Muting a tab cancels any pending settled alert before it fires.
        feed(pane, "\u{1b}]7501;state=blocked:kind=permission:app=antigravity:msg=QXBwbHk/\u{7}")
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        model.setTabMuted(tabID, muted: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.18))
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(sounds.isEmpty)
    }
}
