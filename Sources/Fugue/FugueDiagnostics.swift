import AppKit
import Charts
import CryptoKit
import Darwin
import FugueFoundation
import FugueServerSettingsKit
import IOKit
import OSLog
import os
import SwiftUI

/// Local counterpart of the Diagnostics window (Window › Diagnostics, ⇧⌘,): the Fugue
/// Server page (`fugue-server`'s status and log), and the binary and GPU pages.
enum FugueDiagnosticsPage: String, CaseIterable, Identifiable {
    case server, binary, gpu
    var id: String { rawValue }
    var title: String {
        switch self {
        case .server: return L("Fugue Server")
        case .binary: return L("Fugue Binary")
        case .gpu: return "GPU"
        }
    }
    var symbol: String {
        switch self {
        case .server: return "server.rack"
        case .binary: return "apple.terminal"
        case .gpu: return "gauge.with.dots.needle.33percent"
        }
    }
}

/// The page the Diagnostics window shows; set before it is presented to open another page.
private final class DiagnosticsNavigation: ObservableObject {
    @Published var page: FugueDiagnosticsPage?
    init(page: FugueDiagnosticsPage) { self.page = page }
}

final class FugueDiagnosticsWindow: NSWindow {
    private static let presenter = SingletonUtilityWindowController<FugueDiagnosticsWindow, FugueDiagnosticsView>()

    private static let navigation = DiagnosticsNavigation(page: .server)

    static func show(model: WorkspaceModel?, initialPage: FugueDiagnosticsPage = .server) {
        navigation.page = initialPage
        let theme = model.map { TerminalTheme(dark: $0.dark, theme: $0.theme, interface: $0.interfaceAppearance) }
        let tinted = model?.interfaceAppearance.tintWithTheme ?? false
        presenter.present(
            makeVisible: true,
            activate: false,
            makeWindow: {
                FugueDiagnosticsWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
            },
            configure: { window in
                window.title = initialPage.title
                window.subtitle = L("Diagnostics")
                window.toolbarStyle = .unified
                window.identifier = NSUserInterfaceItemIdentifier("diagnostics")
                if let model {
                    window.appearance = NSAppearance(named: model.dark ? .darkAqua : .aqua)
                }
                window.setFrameAutosaveName("Diagnostics")
                if !window.setFrameUsingName("Diagnostics") {
                    window.setContentSize(NSSize(width: 960, height: 600))
                    window.center()
                }
            },
            content: { window in
                FugueDiagnosticsView(
                    nav: navigation,
                    endpoint: model?.localControlEndpoint ?? "",
                    accent: theme?.accentSolid,
                    background: tinted ? theme?.windowSurface : nil
                ) { [weak window] page in
                    window?.title = page.title
                }
            }
        )
    }
}

private struct FugueDiagnosticsView: View {
    @ObservedObject var nav: DiagnosticsNavigation
    let endpoint: String
    let accent: Color?
    let background: Color?
    let titleChanged: (FugueDiagnosticsPage) -> Void
    @StateObject private var gpu = GPUUsageSampler()
    private func syncGPUSampling(for selectedPage: FugueDiagnosticsPage?) {
        if (selectedPage ?? .server) == .gpu {
            gpu.start()
        } else {
            gpu.stop()
        }
    }
    var body: some View {
        NavigationSplitView {
            List(FugueDiagnosticsPage.allCases, selection: $nav.page) { page in
                Label(page.title, systemImage: page.symbol).tag(page)
            }
            .navigationSplitViewColumnWidth(min: 148, ideal: 148, max: 220)
            .accessibilityLabel("Sidebar")
        } detail: {
            Group {
                switch nav.page ?? .server {
                case .server: FugueServerDiagnostics()
                case .binary: FugueBinaryDiagnostics(endpoint: endpoint)
                case .gpu: FugueGPUDiagnostics(sampler: gpu)
                }
            }
            .scrollContentBackground(background == nil ? .automatic : .hidden)
            .background(background ?? .clear)
            .navigationTitle((nav.page ?? .server).title)
            .navigationSubtitle("Diagnostics")
        }
        .tint(accent ?? .accentColor)
        .onChange(of: nav.page) { _, value in
            titleChanged(value ?? .server)
            syncGPUSampling(for: value)
        }
        .onAppear { syncGPUSampling(for: nav.page) }
        .onDisappear { gpu.stop() }
    }
}

private struct FugueServerDiagnostics: View {
    @ObservedObject private var monitor = FugueServerMonitor.shared
    @ObservedObject private var catchUp = InstallCatchUpController.shared
    @State private var logTail = ""

    private var logFileURL: URL {
        FugueServerRuntime.defaultStateDirectory().appendingPathComponent("server.log")
    }

    private func reloadLogs() {
        guard let data = try? Data(contentsOf: logFileURL) else {
            logTail = ""
            return
        }
        let slice = data.count > 16384 ? data.suffix(16384) : data
        logTail = String(decoding: slice, as: UTF8.self)
    }

    private func formatUptime(_ seconds: Int64) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let m = seconds / 60
        if m < 60 { return "\(m)m \(seconds % 60)s" }
        let h = m / 60
        if h < 24 { return "\(h)h \(m % 60)m" }
        return "\(h / 24)d \(h % 24)h"
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    switch monitor.status {
                    case .running(let info):
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("Fugue Server is running"))
                                    .font(.headline)
                                Text("v\(info.version) · PID \(info.server_pid) · \(info.session_count) \(L("sessions")) · \(info.block_count) \(L("terminals"))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    case .starting:
                        Label(L("Starting Fugue Server…"), systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(.orange)
                    case .restarting:
                        Label(L("Restarting Fugue Server…"), systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(.orange)
                    case .stopped:
                        Label(L("Fugue Server is stopped"), systemImage: "stop.circle.fill")
                            .foregroundStyle(.secondary)
                    case .unavailable(let reason):
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("Fugue Server is unavailable"))
                                    .font(.headline)
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                        }
                    }
                    Spacer()
                    if monitor.status.isRunning {
                        if catchUp.offersServerUpdate {
                            // The install carries another server than this one (`InstallCatchUpController`).
                            Button(L("Update Server")) { catchUp.restartServerNow() }
                                .buttonStyle(.borderedProminent)
                                .help(L("Restarting closes your terminals and restores them"))
                        }
                        Button(L("Restart Server")) {
                            (NSApp.delegate as? AppDelegate)?.restartFugueServer(nil)
                        }
                        Button(L("Stop Server")) {
                            (NSApp.delegate as? AppDelegate)?.stopFugueServer(nil)
                        }
                    } else if case .stopped = monitor.status {
                        Button(L("Start Server")) {
                            (NSApp.delegate as? AppDelegate)?.startFugueServer(nil)
                        }
                        .buttonStyle(.borderedProminent)
                    } else if case .unavailable = monitor.status {
                        Button(L("Start Server")) {
                            (NSApp.delegate as? AppDelegate)?.startFugueServer(nil)
                        }
                    }
                }
            }

            if case .running(let info) = monitor.status {
                Section(header: SettingsSectionHeader("Server")) {
                    CopyableRow(label: "Version", value: "\(info.version) (protocol v\(info.protocolVersion))")
                    CopyableRow(label: "Process ID", value: "\(info.server_pid)", monospaced: true)
                    LabeledContent { Text(formatUptime(info.uptime_seconds)) } label: { Text("Uptime").foregroundStyle(.secondary) }
                    LabeledContent {
                        Text(L(format: "%d sessions · %d tabs · %d terminals", info.session_count, info.window_count, info.block_count))
                    } label: { Text("Active").foregroundStyle(.secondary) }
                    if let binary = FugueServerClient.resolveServerBinary() {
                        CopyableRow(label: "Binary", value: binary, monospaced: true)
                    }
                    if let sock = info.server_socket {
                        CopyableRow(label: "Endpoint", value: "unix://\(sock)", monospaced: true)
                    }
                    if let ctrl = info.control_socket {
                        CopyableRow(label: "CLI Socket", value: ctrl, monospaced: true)
                    }
                    // Configuration, token, relay identity and Feishu bindings (kept across reboots).
                    CopyableRow(label: "Settings Folder", value: info.state_dir, monospaced: true)
                    if let mobile = info.mobile_url {
                        LabeledContent {
                            HStack(spacing: 8) {
                                Text(mobile)
                                    .font(.system(.body, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button(L("Open")) {
                                    if let url = URL(string: mobile) { NSWorkspace.shared.open(url) }
                                }
                                .controlSize(.small)
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(mobile, forType: .string)
                                } label: { Image(systemName: "doc.on.doc") }
                                    .buttonStyle(.borderless)
                            }
                        } label: { Text("Mobile Web").foregroundStyle(.secondary) }
                    }
                    let pairing = MobilePairing.resolve(info)
                    if let phoneURL = pairing.url {
                        CopyableRow(label: "Phone Pairing", value: phoneURL, monospaced: true)
                    } else {
                        LabeledContent {
                            Text(pairing.caption).fixedSize(horizontal: false, vertical: true)
                        } label: { Text("Phone Pairing").foregroundStyle(.secondary) }
                    }
                    LabeledContent {
                        if info.feishu_enabled {
                            let bot = info.feishu_bot_name.map { " (\($0))" } ?? ""
                            Text("\(serverStateText(info.feishu_state, L))\(bot) · \(info.feishu_bindings) \(L("bound"))")
                        } else {
                            Text("Disabled").foregroundStyle(.secondary)
                        }
                    } label: { Text("Feishu").foregroundStyle(.secondary) }
                }
            } else if let binary = FugueServerClient.resolveServerBinary() {
                Section(header: SettingsSectionHeader("Installation")) {
                    CopyableRow(label: "Binary", value: binary, monospaced: true)
                    CopyableRow(label: "State Directory", value: FugueServerRuntime.defaultStateDirectory().path, monospaced: true)
                }
            }

            Section(header: HStack {
                SettingsSectionHeader("Server Logs")
                Spacer()
                Button(L("Refresh")) { reloadLogs(); monitor.refreshNow() }
                    .controlSize(.small)
                Button(L("Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(logTail, forType: .string)
                }
                .controlSize(.small)
                .disabled(logTail.isEmpty)
                Button(L("Clear")) {
                    try? Data().write(to: logFileURL)
                    logTail = ""
                }
                .controlSize(.small)
                .disabled(logTail.isEmpty)
            }) {
                ScrollView {
                    Text(logTail.isEmpty ? L("No server log output yet.") : logTail)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(logTail.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(6)
                }
                .frame(minHeight: 140, maxHeight: 240)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            monitor.refreshNow()
            reloadLogs()
        }
    }
}

enum FugueExecutableDigest {
    private static let cache = OSAllocatedUnfairLock(initialState: [URL: String]())

    static func cached(for url: URL?) -> String? {
        guard let url else { return nil }
        return cache.withLock { $0[url] }
    }

    static func compute(for url: URL?) -> String {
        guard let url else { return "Unavailable" }
        if let existing = cache.withLock({ $0[url] }) {
            return existing
        }
        let digest: String
        if let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
            digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        } else {
            digest = "Unavailable"
        }
        cache.withLock { store in
            if store.count >= 16 { store.removeAll() }
            store[url] = digest
        }
        return digest
    }

    static func load(for url: URL? = Bundle.main.executableURL, completion: @escaping (String) -> Void) {
        if let existing = cached(for: url) {
            completion(existing)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let digest = compute(for: url)
            DispatchQueue.main.async {
                completion(digest)
            }
        }
    }
}

/// Builds a redacted, share-safe diagnostics bundle covering version, process memory,
/// CLI/helper status, Lua config health, and recent in-process unified logs (`OSLogStore`).
enum FugueDiagnosticsExporter {
    static func processPhysicalFootprintMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    static func recentProcessLogs(minutes: TimeInterval = 10, maxEntries: Int = 150) -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else {
            return []
        }
        let since = store.position(date: Date().addingTimeInterval(-max(1, minutes * 60)))
        let predicate = NSPredicate(format: "subsystem == %@", FugueLog.subsystem)
        guard let entries = try? store.getEntries(at: since, matching: predicate) else {
            return []
        }
        let formatter = ISO8601DateFormatter()
        var lines: [String] = []
        for entry in entries {
            guard let log = entry as? OSLogEntryLog else { continue }
            lines.append("[\(formatter.string(from: log.date))] [\(log.category)] \(log.composedMessage)")
        }
        if lines.count > maxEntries {
            return Array(lines.suffix(maxEntries))
        }
        return lines
    }

    static func redact(_ raw: String, homeDirectory: String = NSHomeDirectory()) -> String {
        var sanitized = FeishuStreamingCardBuilder.redactSecrets(raw)
        if !homeDirectory.isEmpty && homeDirectory != "/" {
            sanitized = sanitized.replacingOccurrences(of: homeDirectory, with: "~")
        }
        return sanitized
    }

    static func buildRedactedReport(
        endpoint: String,
        executableDigest: String,
        recentLogMinutes: TimeInterval = 10,
        maxLogEntries: Int = 150,
        includeSystemLogs: Bool = true,
        additionalNotes: String? = nil
    ) -> String {
        let installation = DeveloperInstallation(endpoint: endpoint)
        let processInfo = ProcessInfo.processInfo
        let formatter = ISO8601DateFormatter()
        var sections: [String] = []
        sections.append("# Fugue Diagnostics Report (Redacted)")
        sections.append("Generated: \(formatter.string(from: Date()))")
        sections.append("")
        sections.append("## Application")
        sections.append("Version: \(installation.version) (\(installation.build))")
        sections.append("Bundle ID: \(Bundle.main.bundleIdentifier ?? "unknown")")
        sections.append("Executable SHA-256: \(executableDigest)")
        sections.append("CLI Ready: \(installation.cliReady)")
        sections.append("PTY Helper Ready: \(installation.helperReady)")
        sections.append("Language: \(Localization.shared.language.rawValue) (resolved: \(Localization.shared.language.resolved.rawValue))")
        if !endpoint.isEmpty {
            sections.append("Local Control Endpoint: \(endpoint)")
        }
        sections.append("")
        sections.append("## Runtime & System")
        sections.append("macOS: \(processInfo.operatingSystemVersionString)")
        sections.append("CPU Cores: \(processInfo.activeProcessorCount) / \(processInfo.processorCount)")
        sections.append(String(format: "System RAM: %.1f GiB", Double(processInfo.physicalMemory) / (1024.0 * 1024.0 * 1024.0)))
        if let rssMB = processPhysicalFootprintMB() {
            sections.append(String(format: "Process Physical Footprint: %.1f MiB", rssMB))
        }
        sections.append(String(format: "System Uptime: %.0fs", processInfo.systemUptime))

        if let notes = additionalNotes, !notes.isEmpty {
            sections.append("")
            sections.append("## Notes")
            sections.append(notes)
        }

        if includeSystemLogs {
            let logs = recentProcessLogs(minutes: recentLogMinutes, maxEntries: maxLogEntries)
            sections.append("")
            sections.append("## Recent Process Logs (\(logs.count) entries)")
            if logs.isEmpty {
                sections.append("(No recent subsystem log entries in the last \(Int(recentLogMinutes)) minutes.)")
            } else {
                sections.append(contentsOf: logs)
            }
        }

        return redact(sections.joined(separator: "\n"))
    }

    @MainActor
    static func exportWithSavePanel(endpoint: String, executableDigest: String) {
        let report = buildRedactedReport(endpoint: endpoint, executableDigest: executableDigest)
        let panel = NSSavePanel()
        panel.title = L("Export Redacted Diagnostics")
        panel.nameFieldStringValue = "fugue-diagnostics-\(Int(Date().timeIntervalSince1970)).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try report.write(to: url, atomically: true, encoding: .utf8)
            FugueLog.diagnostics.info("Exported redacted diagnostics report")
        } catch {
            FugueLog.diagnostics.error("Failed to export diagnostics report: \(error.localizedDescription, privacy: .public)")
        }
    }
}

private struct CopyableRow: View {
    let label: String, value: String
    var monospaced = false
    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                Text(value).font(monospaced ? .system(.body, design: .monospaced) : .body).textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(value)
                Button {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).help(L(format: "Copy %@", L(label))).accessibilityLabel(L("Copy"))
            }
        } label: { Text(L(label)).foregroundStyle(.secondary) }
    }
}

private struct FugueBinaryDiagnostics: View {
    let endpoint: String
    @State private var executableDigest = FugueExecutableDigest.cached(for: Bundle.main.executableURL) ?? L("Calculating…")
    @State private var copiedFeedback = false
    private var installation: DeveloperInstallation { DeveloperInstallation(endpoint: endpoint) }
    var body: some View {
        let ready = installation.cliReady && installation.helperReady
        Form {
            Section {
                Label {
                    Text(ready ? "Included Fugue ready" : "Included Fugue tools unavailable")
                } icon: {
                    Image(systemName: ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(ready ? Color.green : Color.orange)
                }
            }
            Section(header: SettingsSectionHeader("Installation")) {
                LabeledContent { Text("Included with Fugue.app") } label: { Text("Kind").foregroundStyle(.secondary) }
                CopyableRow(label: "Version", value: installation.version + " (" + installation.build + ")")
                CopyableRow(label: "Final SHA-256", value: executableDigest, monospaced: true)
            }
            Section(header: SettingsSectionHeader("Support Bundle")) {
                HStack(spacing: 10) {
                    Button {
                        FugueDiagnosticsExporter.exportWithSavePanel(endpoint: endpoint, executableDigest: executableDigest)
                    } label: {
                        Label(L("Export Redacted Diagnostics…"), systemImage: "square.and.arrow.up")
                    }
                    Button {
                        let report = FugueDiagnosticsExporter.buildRedactedReport(endpoint: endpoint, executableDigest: executableDigest)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                        copiedFeedback = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedFeedback = false }
                    } label: {
                        Label(copiedFeedback ? L("Copied") : L("Copy Diagnostics"), systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
                    }
                }
                Text("Exports version, system memory, CLI readiness, and recent process logs with API keys, tokens, and home paths automatically redacted.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
            .onAppear {
                FugueExecutableDigest.load { executableDigest = $0 }
            }
    }
}

/// Samples each process's accumulated GPU time from the IOAccelerator user
/// clients once a second, as the GPU page does.
final class GPUUsageSampler: ObservableObject {
    struct Sample: Identifiable { let id = UUID(); let time: Date; let fugue: Double; let windowServer: Double }
    struct Share { var now = 0.0, mean = 0.0, peak = 0.0 }
    private final class Baseline: @unchecked Sendable {
        var entries: [Int32: (name: String, time: UInt64)]?
        var date = Date()
    }
    @Published private(set) var history: [Sample] = []
    @Published private(set) var fugue = Share()
    @Published private(set) var windowServer = Share()
    @Published private(set) var total = Share()
    @Published private(set) var others: [(name: String, share: Double)] = []
    private struct TimerState {
        var timer: DispatchSourceTimer?
        var generation: UInt64 = 0
    }
    private let stateLock = OSAllocatedUnfairLock(initialState: TimerState())
    private let sampleQueue = DispatchQueue(label: "fugue.diagnostics.gpu", qos: .utility)
    private let interval: TimeInterval
    private let reader: () -> [Int32: (name: String, time: UInt64)]

    init(
        interval: TimeInterval = 1,
        reader: @escaping () -> [Int32: (name: String, time: UInt64)] = GPUUsageSampler.read
    ) {
        self.interval = max(0.01, interval)
        self.reader = reader
    }

    deinit { stop() }

    var isSampling: Bool {
        stateLock.withLock { $0.timer != nil }
    }

    private func isCurrentGeneration(_ expected: UInt64) -> Bool {
        stateLock.withLock { $0.generation == expected && $0.timer != nil }
    }

    func start() {
        let activeGeneration: UInt64? = stateLock.withLock { state in
            guard state.timer == nil else { return nil }
            state.generation &+= 1
            return state.generation
        }
        guard let activeGeneration else { return }
        let read = reader
        let samplingInterval = interval
        let baseline = Baseline()
        let source = DispatchSource.makeTimerSource(queue: sampleQueue)
        source.schedule(deadline: .now(), repeating: samplingInterval, leeway: .milliseconds(50))
        source.setEventHandler { [weak self] in
            guard let self, self.isCurrentGeneration(activeGeneration) else { return }
            let current = read()
            let now = Date()
            guard let beforeMap = baseline.entries else {
                baseline.entries = current
                baseline.date = now
                return
            }
            let elapsed = max(0.001, now.timeIntervalSince(baseline.date)) * 1_000_000_000
            var shares: [Int32: (String, Double)] = [:]
            for (pid, entry) in current {
                let before = beforeMap[pid]?.time ?? entry.time
                shares[pid] = (entry.name, min(1, Double(entry.time &- before) / elapsed))
            }
            baseline.entries = current
            baseline.date = now
            let me = getpid()
            let fugueShare = shares[me]?.1 ?? 0
            let serverShare = shares.values.filter { $0.0 == "WindowServer" }.map(\.1).reduce(0, +)
            let sample = Sample(time: now, fugue: fugueShare * 100, windowServer: serverShare * 100)
            let others = shares.filter { $0.key != me && $0.value.0 != "WindowServer" && $0.value.1 > 0.0005 }
                .map { (name: $0.value.0, share: $0.value.1 * 100) }
                .sorted { $0.share > $1.share }
                .prefix(5)
                .map { $0 }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrentGeneration(activeGeneration) else { return }
                self.history.append(sample)
                if self.history.count > 120 { self.history.removeFirst(self.history.count - 120) }
                func share(_ values: [Double], now: Double) -> Share {
                    Share(now: now, mean: values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count), peak: values.max() ?? 0)
                }
                self.fugue = share(self.history.map(\.fugue), now: fugueShare * 100)
                self.windowServer = share(self.history.map(\.windowServer), now: serverShare * 100)
                self.total = share(self.history.map { $0.fugue + $0.windowServer }, now: (fugueShare + serverShare) * 100)
                self.others = others
            }
        }
        let installed = stateLock.withLock { state -> Bool in
            guard state.generation == activeGeneration, state.timer == nil else { return false }
            state.timer = source
            return true
        }
        if installed {
            source.resume()
        } else {
            source.cancel()
        }
    }

    func stop() {
        let activeTimer: DispatchSourceTimer? = stateLock.withLock { state in
            state.generation &+= 1
            let existing = state.timer
            state.timer = nil
            return existing
        }
        activeTimer?.cancel()
    }
    static func read() -> [Int32: (name: String, time: UInt64)] {
        var result: [Int32: (name: String, time: UInt64)] = [:]
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return result }
        defer { IOObjectRelease(iterator) }
        while case let accelerator = IOIteratorNext(iterator), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
            while case let client = IOIteratorNext(children), client != 0 {
                defer { IOObjectRelease(client) }
                var properties: Unmanaged<CFMutableDictionary>?
                guard IORegistryEntryCreateCFProperties(client, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                      let dictionary = properties?.takeRetainedValue() as? [String: Any],
                      let creator = dictionary["IOUserClientCreator"] as? String,
                      let usage = dictionary["AppUsage"] as? [[String: Any]] else { continue }
                // "pid 123, name"
                let parts = creator.split(separator: ",", maxSplits: 1)
                guard let pid = Int32(parts.first?.replacingOccurrences(of: "pid ", with: "") ?? "") else { continue }
                let name = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : "pid \(pid)"
                let time = usage.compactMap { ($0["accumulatedGPUTime"] as? NSNumber)?.uint64Value }.reduce(0, &+)
                result[pid] = (name, (result[pid]?.time ?? 0) &+ time)
            }
            IOObjectRelease(children)
        }
        return result
    }
}

private struct FugueGPUDiagnostics: View {
    @ObservedObject var sampler: GPUUsageSampler
    private func percent(_ value: Double) -> String { String(format: "%.1f%%", value) }
    var body: some View {
        Form {
            Section(header: VStack(alignment: .leading, spacing: 14) {
                Text("GPU").font(.system(size: 22, weight: .bold)).foregroundStyle(.primary)
                Text("Usage").font(.system(size: 13)).foregroundStyle(.primary)
            }) {
                Grid(alignment: .trailing, horizontalSpacing: 28, verticalSpacing: 6) {
                    GridRow { Text(""); Text("Now"); Text("Mean"); Text("Peak") }.font(.caption).foregroundStyle(.secondary)
                    row("Fugue", sampler.fugue)
                    row("WindowServer", sampler.windowServer)
                    row("Total", sampler.total).fontWeight(.semibold)
                }.monospacedDigit()
            }
            Section(header: SettingsSectionHeader("Last 120 Seconds")) {
                Chart(sampler.history) { sample in
                    LineMark(x: .value("Time", sample.time), y: .value("% of GPU", sample.fugue)).foregroundStyle(by: .value("Process", "Fugue"))
                    LineMark(x: .value("Time", sample.time), y: .value("% of GPU", sample.windowServer)).foregroundStyle(by: .value("Process", "WindowServer"))
                }
                .chartForegroundStyleScale(["Fugue": Color.blue, "WindowServer": Color.green])
                .chartXAxis(.hidden)
                .chartYAxisLabel("% of GPU")
                .frame(height: 220)
                .accessibilityLabel("GPU usage over the last 120 seconds")
            }
            Section {
                if sampler.others.isEmpty { Text("No other process used the GPU in the last second.").foregroundStyle(.secondary) }
                ForEach(Array(sampler.others.enumerated()), id: \.offset) { _, entry in
                    LabeledContent(entry.name) { Text(percent(entry.share)).monospacedDigit() }
                }
            } header: { SettingsSectionHeader("Other Processes") } footer: {
                Text("Shares are of one GPU's time over each one-second sample. WindowServer composites Fugue's terminals into the window, so terminal output that redraws often also shows up there rather than under Fugue. Other windows add to WindowServer's share too.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }
    private func row(_ name: String, _ share: GPUUsageSampler.Share) -> some View {
        GridRow {
            Text(name).gridColumnAlignment(.leading)
            Text(percent(share.now)); Text(percent(share.mean)); Text(percent(share.peak))
        }
    }
}
