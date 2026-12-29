import AppKit
import SwiftUI

/// Scheduled Tasks, laid out as the Terminal's page (`FeishuScheduledTasksSettingsView`): without
/// a connected, enabled bot one card that says so; else the tasks the server runs
/// (`feishu.schedule.*`) as rows of a card, and Schedule Defaults (the `schedule` part of the
/// server's Feishu settings) edited as a draft with Reset and Apply.
///
/// The rows, their order and their wording are the Terminal's; `ServerSettingsDriftTests`
/// (FugueTests) fails when the Terminal's page names an item this one does not.
struct SchedulesPage: View {
    @ObservedObject var store: ServerSettingsStore
    @Environment(\.serverSettingsHosting) private var hosting
    var openFeishu: () -> Void
    @State private var editing: ScheduleEditorModel?
    @State private var inspectingRuns: ScheduledTaskDTO?
    @State private var deleting: ScheduledTaskDTO?
    @State private var defaultsDraft = ScheduleDefaultsDraft(schedule: [:])
    @State private var defaultsError: String?
    @State private var checkingCalendars = false

    /// `FeishuBridgePreferences.defaultScheduleTitleTemplate`.
    static let builtInTitleTemplate = "⏰ {{name}} {{date}}"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !store.supports(ServerSettingsFeature.feishuSchedules) {
                SSCard { SSCardRow { Text(SL("This Fugue Server does not run scheduled tasks. Update it to manage them here.")).ssDetail() } }
            } else if store.feishuConfig?.hasCredentials != true {
                feishuRequiredCard(
                    title: SL("Connect Feishu to use Scheduled Tasks"),
                    detail: SL("Scheduled tasks require a connected Feishu bot. Connect your bot in Integrations › Feishu first."))
            } else if store.feishuConfig?.enabled != true {
                feishuRequiredCard(
                    title: SL("Enable Feishu to use Scheduled Tasks"),
                    detail: SL("The Feishu bridge is currently paused. Enable it in Integrations › Feishu to manage and run scheduled tasks."))
            } else {
                VStack(alignment: .leading, spacing: 28) {
                    tasksSection
                    defaultsSection
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("fugue-schedule-section")
            }
        }
        .id("feishu-scheduled-tasks")
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-schedules-page")
        .onAppear { syncDefaultsDraft() }
        .onChange(of: savedDefaults) { _, _ in syncDefaultsDraft() }
        .task(id: store.feishuConfig?.appID) { if store.feishuChats.isEmpty { await store.refreshFeishuChats() } }
        .sheet(item: $editing) { model in
            ScheduleEditorSheet(model: model, store: store) { editing = nil }
                .settingsInputsWithoutFocusRing()
        }
        .sheet(item: $inspectingRuns) { task in
            ScheduleRunsSheet(store: store, task: task) { inspectingRuns = nil }
                .settingsInputsWithoutFocusRing()
        }
        .alert(Self.deleteTitle(deleting?.name ?? ""),
               isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { task in
            Button(SL("Cancel"), role: .cancel) { deleting = nil }
                .accessibilityIdentifier("fugue-schedule-delete-cancel")
            Button(SL("Delete"), role: .destructive) {
                Task { await store.deleteScheduledTask(id: task.id) }
                deleting = nil
            }
            .accessibilityIdentifier("fugue-schedule-delete-confirm")
        } message: { _ in
            Text(SL("This scheduled task will be removed and will no longer run. Existing run history is kept."))
        }
    }

    static func deleteTitle(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return SL(format: "Delete scheduled task “%@”?", trimmed.isEmpty ? SL("Untitled Task") : trimmed)
    }

    private func feishuRequiredCard(title: String, detail: String) -> some View {
        SSCard {
            SSCardRow(horizontal: 12, vertical: 14) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: ServerSettingsPage.schedules.symbol)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(
                            LinearGradient(colors: [Color(red: 0.35, green: 0.56, blue: 0.99), Color(red: 0.22, green: 0.36, blue: 0.90)],
                                           startPoint: .top, endPoint: .bottom),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.system(size: 13, weight: .medium))
                        Text(detail)
                            .ssDetail()
                            .fixedSize(horizontal: false, vertical: true)
                        Button(SL("Go to Feishu Settings"), action: openFeishu)
                            .controlSize(.small)
                            .padding(.top, 4)
                            .accessibilityIdentifier("fugue-schedules-open-feishu")
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .accessibilityIdentifier("fugue-schedules-feishu-required-card")
    }

    // MARK: Tasks

    private var tasks: [ScheduledTaskDTO] { store.schedules?.tasks ?? [] }
    private var schedule: [String: Any] { store.feishuConfig?.schedule ?? [:] }

    private var tasksSection: some View {
        SSCardSection(
            title: "Scheduled Tasks",
            subtitle: "Run recurring cron, interval, or one-shot Feishu agent tasks with optional China statutory workday calendar filtering",
            accessory: {
                HStack(spacing: 8) {
                    if !tasks.isEmpty {
                        Text(verbatim: "\(tasks.filter { $0.state == "active" }.count)/\(tasks.count)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .help(SL("Enabled tasks / all tasks"))
                    }
                    Button(SL("Add Task…")) { editing = ScheduleEditorModel(defaultAgent: store.feishuConfig?.defaultLauncherAgent ?? "claude") }
                        .accessibilityIdentifier("fugue-schedule-add-button")
                }
            }) {
            SSCard {
                if tasks.isEmpty {
                    SSCardRow {
                        Text(SL("No scheduled tasks yet. Add one to run an agent on a schedule and post its run to Feishu."))
                            .ssDetail()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                        if index > 0 { SSCardRule() }
                        row(task)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("fugue-schedule-task-list")
            if let today = Self.chinaCalendarToday(store.workCalendars) {
                Text(today)
                    .ssFootnote()
                    .padding(.horizontal, 10)
            }
            SSErrorText(text: store.errors[.feishuSchedules])
        }
    }

    /// What today is in the China work calendar, as the Terminal words it under its task list
    /// ("China Statutory Work Calendar: Rest day (2026-12-12)"); nil when the server did not say.
    static func chinaCalendarToday(_ calendars: [WorkCalendarDTO]) -> String? {
        guard let calendar = calendars.first(where: { $0.id == "cn" }), let status = calendar.todayStatus else { return nil }
        let name = SL("China Statutory Work Calendar")
        switch status {
        case "working": return SL(format: "%@: Workday (%@)", name, calendar.todayDate ?? "")
        case "rest": return SL(format: "%@: Rest day (%@)", name, calendar.todayDate ?? "")
        case "bypassed": return SL(format: "%@: Manual run (calendar bypassed)", name)
        case "error": return SL(format: "%@: Calendar error (%@)", name, calendar.todayReason ?? "")
        default: return nil
        }
    }

    /// A task as the Terminal lists its tasks (FugueSettingsUI's `SettingsItemRow`): status dot,
    /// name and badges; the schedule and target, the next and last run, the ledger; then Run Now,
    /// Pause/Resume, Edit, Runs, with Delete at the end.
    private func row(_ task: ScheduledTaskDTO) -> some View {
        let paused = task.state == "paused"
        let completed = task.state == "completed"
        let short = String(task.id.prefix(8))
        let expired = store.expiredCalendarTaskIDs.contains(task.id)
        let dot: Color = paused ? Color.secondary.opacity(0.45) : completed ? .blue : expired ? .orange : .green
        return SettingsItemRow(
            name: task.name,
            dot: dot,
            nameIdentifier: "fugue-schedule-task-name-\(short)",
            badges: { rowBadges(task, short: short) },
            details: { rowDetails(task, short: short) },
            actions: { rowActions(task, short: short) },
            trailing: {
                Button(SL("Delete")) { deleting = task }
                    .foregroundStyle(.red)
                    .fixedSize()
                    .help(SL("Delete this task and its run history"))
                    .accessibilityIdentifier("fugue-schedule-task-delete-\(short)")
            }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-schedule-task-row-\(short)")
    }

    @ViewBuilder private func rowBadges(_ task: ScheduledTaskDTO, short: String) -> some View {
        let paused = task.state == "paused"
        let completed = task.state == "completed"
        // An enabled task whose work calendar has run out says so in place of "Enabled"; a paused
        // one says it beside "Paused".
        let expired = store.expiredCalendarTaskIDs.contains(task.id)
        let label = paused ? SL("Paused") : completed ? SL("Completed") : expired ? SL("Calendar Expired") : SL("Enabled")
        let tone: SettingsBadge.Tone = paused ? .neutral : completed ? .info : expired ? .critical : .positive
        SettingsBadge(label, tone: tone)
            .accessibilityIdentifier("fugue-schedule-task-status-\(short)")
        if paused && expired { SettingsBadge(SL("Calendar Expired"), tone: .critical) }
        if task.silent { SettingsBadge(SL("Silent"), tone: .neutral) }
    }

    @ViewBuilder private func rowDetails(_ task: ScheduledTaskDTO, short: String) -> some View {
        let stats = task.stats
        let dispatched = stats?.dispatched ?? 0
        let skipped = stats?.skipped ?? 0
        let missed = stats?.missed ?? 0
        let failed = stats?.failed ?? 0
        let done = stats?.completed ?? 0
        let failing = stats?.consecutiveFailures ?? 0
        let metadata = Self.twoPart(Self.schedulePart(task, schedule: schedule), Self.targetPart(task, schedule: schedule, chats: store.feishuChats), tail: .secondary)
        let timing = Self.twoPart(Self.nextPart(task), Self.lastPart(task), tail: Self.outcomeColor(task.lastRunOutcome))
        Text(metadata)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("fugue-schedule-task-metadata-\(short)")
        Text(timing)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("fugue-schedule-task-timing-\(short)")
        if dispatched + skipped + missed + failed > 0 || failing > 0 {
            HStack(spacing: 6) {
                Text(SL(format: "Runs %d · Done %d · Skipped %d · Failed %d · Missed %d", dispatched, done, skipped, failed, missed))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("fugue-schedule-task-ledger-\(short)")
                if failing > 0 {
                    Text(verbatim: "·").font(.system(size: 11)).foregroundStyle(.red)
                    Text(SL(format: "Consecutive failures: %d", failing))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("fugue-schedule-task-streak-\(short)")
                }
            }
        }
    }

    @ViewBuilder private func rowActions(_ task: ScheduledTaskDTO, short: String) -> some View {
        let paused = task.state != "active"
        Button(SL("Run Now")) { Task { await store.runScheduledTask(id: task.id) } }
            .fixedSize()
            .accessibilityIdentifier("fugue-schedule-task-run-\(short)")
        Button(SL(paused ? "Resume" : "Pause")) { Task { await store.setScheduledTaskPaused(id: task.id, paused: !paused) } }
            .fixedSize()
            .accessibilityIdentifier("fugue-schedule-task-toggle-\(short)")
        Button(SL("Edit")) { editing = ScheduleEditorModel(task: task) }
            .fixedSize()
            .accessibilityIdentifier("fugue-schedule-task-edit-\(short)")
        Button(SL("Runs")) { inspectingRuns = task }
            .fixedSize()
            .accessibilityIdentifier("fugue-schedule-task-runs-\(short)")
    }

    /// Two parts joined by " · ": the first monospaced, as the Terminal's task lines.
    static func twoPart(_ head: String, _ tail: String, tail color: Color) -> AttributedString {
        var result = AttributedString(head)
        result.font = .system(size: 11, design: .monospaced)
        result.foregroundColor = .secondary
        var separator = AttributedString(" · ")
        separator.font = .system(size: 11)
        separator.foregroundColor = .secondary
        var last = AttributedString(tail)
        last.font = .system(size: 11)
        last.foregroundColor = color
        result.append(separator)
        result.append(last)
        return result
    }

    /// "0 9 * * 1-5 · Asia/Shanghai · cn/Workday", as `FeishuScheduleDisplayHelpers.taskMetadataLine`.
    static func schedulePart(_ task: ScheduledTaskDTO, schedule: [String: Any] = [:]) -> String {
        let summary = triggerText(task.trigger)
        // The zone the task runs in: its own (cron), else the default, else this Mac's.
        let fallback = (schedule["default_time_zone"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? TimeZone.current.identifier
        let zone = task.trigger.type == "cron" ? (task.trigger.timeZoneID.flatMap { $0.isEmpty ? nil : $0 } ?? fallback) : fallback
        let zoneSuffix = summary.contains("(\(zone))") ? "" : " · \(zone)"
        let calendar = (task.calendarID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let calendarSuffix = calendar.isEmpty ? "" : " · \(calendar)/\(SL(task.calendarDayType == "restday" ? "Rest day" : "Workday"))"
        return summary + zoneSuffix + calendarSuffix
    }

    static func targetPart(_ task: ScheduledTaskDTO, schedule: [String: Any], chats: [FeishuChatDTO]) -> String {
        func name(_ target: String) -> String {
            if target.hasPrefix("oc_") {
                if let chat = chats.first(where: { $0.id == target }), !chat.name.isEmpty { return chat.name }
                return target.count > 16 ? "\(target.prefix(10))…\(target.suffix(4))" : target
            }
            return SL("Direct Message")
        }
        let text: String
        if task.target.isEmpty || task.target == "inherit" {
            text = SL(format: "Inherit Default (%@)", name((schedule["default_target"] as? String) ?? "direct"))
        } else {
            text = name(task.target)
        }
        return "\(SL("Target")): \(text)"
    }

    static func nextPart(_ task: ScheduledTaskDTO) -> String {
        "\(SL("Next")): \(task.nextRunAt.flatMap(parseDate).map(timestamp) ?? SL("None"))"
    }

    static func lastPart(_ task: ScheduledTaskDTO) -> String {
        guard let outcome = task.lastRunOutcome, !outcome.isEmpty else { return "\(SL("Last")): \(SL("Never"))" }
        let when = task.lastRunAt.flatMap(parseDate).map { " (\(timestamp($0)))" } ?? ""
        return "\(SL("Last")): \(runOutcomeLabel(outcome))\(when)"
    }

    /// A run's outcome, as `FeishuScheduleRunRecord.Outcome.localizedLabel`.
    static func runOutcomeLabel(_ outcome: String) -> String {
        switch outcome {
        case "dispatched": return SL("Started")
        case "completed": return SL("Completed")
        case "failed": return SL("Run Failed")
        case "timedOut", "timed_out": return SL("Timed Out")
        case "interrupted": return SL("Interrupted")
        case "skippedCalendar", "skipped_calendar": return SL("Skipped (Calendar)")
        case "skippedPrecondition", "skipped_precondition": return SL("Skipped (Precondition)")
        case "skippedOverlap", "skipped_overlap": return SL("Skipped (Overlap)")
        case "missed": return SL("Missed")
        default: return outcome
        }
    }

    static func outcomeColor(_ outcome: String?) -> Color {
        switch outcome {
        case "completed": return .green
        case "dispatched": return .blue
        case "missed": return .orange
        case "failed", "timedOut", "timed_out", "interrupted": return .red
        default: return .secondary
        }
    }

    /// `FeishuScheduleTrigger.displaySummary`.
    static func triggerText(_ trigger: ScheduledTaskDTO.Trigger) -> String {
        switch trigger.type {
        case "interval": return SL(format: "Every %d min", trigger.minutes ?? 0)
        case "once": return trigger.at.flatMap(parseDate).map(timestamp) ?? (trigger.at ?? "")
        default:
            let expression = trigger.expression ?? ""
            if let zone = trigger.timeZoneID, !zone.isEmpty, zone != TimeZone.current.identifier { return "\(expression) (\(zone))" }
            return expression
        }
    }

    /// "2026-12-10 09:00" in this Mac's time zone (`FeishuScheduleTrigger.formatLocalTimestamp`).
    static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func agentLabel(_ id: String) -> String {
        FeishuPage.launcherAgents.first { $0.id == id }?.label ?? id
    }

    static func parseDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    /// What a person types for a one-shot time: ISO 8601 or "2026-12-15 09:00" in local time.
    static func parseOnce(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let date = parseDate(trimmed) { return date }
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }

    // MARK: Defaults

    private var savedDefaults: ScheduleDefaultsDraft { ScheduleDefaultsDraft(schedule: schedule) }

    private func syncDefaultsDraft() {
        defaultsDraft = savedDefaults
        defaultsError = nil
    }

    private func applyDefaultsDraft() {
        defaultsError = nil
        switch defaultsDraft.patch() {
        case .failure(let error): defaultsError = error.message
        case .success(let patch):
            Task {
                if await store.patchFeishu(["schedule": patch]) {
                    syncDefaultsDraft()
                } else {
                    defaultsError = store.errors[.feishu]
                }
            }
        }
    }

    /// A defaults row: the label on the left, the control in a 250 pt column on the right.
    private func defaultsRow<Control: View>(_ title: String, help: String? = nil, @ViewBuilder control: () -> Control) -> some View {
        let field = control()
        return SSCardRow {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(SL(title))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                field
                    .frame(width: 250, alignment: .trailing)
            }
        }
        .help(help.map { SL($0) } ?? "")
    }

    private func numberField(_ placeholder: String, text: Binding<String>, identifier: String) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .font(.system(size: 12, design: .monospaced))
            .frame(width: 63)
            .onChange(of: text.wrappedValue) { _, _ in defaultsError = nil }
            .accessibilityIdentifier(identifier)
    }

    private var defaultsSection: some View {
        SSCardSection(
            title: "Schedule Defaults", subtitle: "Used by every task that does not set its own.",
            accessory: {
                if defaultsDraft.isDirty(comparedTo: savedDefaults) {
                    HStack(spacing: 6) {
                        Button(SL("Reset")) { syncDefaultsDraft() }
                            .accessibilityIdentifier("fugue-schedule-defaults-reset")
                        Button(SL("Apply")) { applyDefaultsDraft() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .accessibilityIdentifier("fugue-schedule-defaults-apply")
                    }
                }
            }) {
            SSCard {
                defaultsRow("Default Target") {
                    VStack(alignment: .trailing, spacing: 6) {
                        Picker("", selection: $defaultsDraft.targetIsGroup) {
                            Text(SL("Direct Message")).tag(false)
                            Text(SL("Dedicated Group")).tag(true)
                        }
                        .labelsHidden()
                        .fixedSize()
                        .onChange(of: defaultsDraft.targetIsGroup) { _, _ in defaultsError = nil }
                        .accessibilityIdentifier("fugue-schedule-defaults-target-mode")
                        if defaultsDraft.targetIsGroup {
                            ScheduleGroupComboField(chatID: $defaultsDraft.targetGroupChatID, store: store,
                                                    textFieldIdentifier: "fugue-schedule-defaults-target-group")
                                .onChange(of: defaultsDraft.targetGroupChatID) { _, _ in defaultsError = nil }
                        }
                    }
                }
                SSCardRule()
                defaultsRow("Default Title Template") {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(Self.builtInTitleTemplate, text: $defaultsDraft.titleTemplate)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .onChange(of: defaultsDraft.titleTemplate) { _, _ in defaultsError = nil }
                            .accessibilityIdentifier("fugue-schedule-defaults-title-template")
                        // The host app renders title templates (the Terminal: "Preview: …").
                        if let preview = hosting.scheduleDefaultTitlePreview {
                            preview(defaultsDraft.titleTemplate, defaultsDraft.timeZone)
                        }
                    }
                }
                SSCardRule()
                defaultsRow("Default Time Zone",
                            help: "Default IANA time zone for new cron tasks and interval/one-shot runtime (leave blank for system time zone).") {
                    TextField(SL(format: "System (%@)", TimeZone.current.identifier), text: $defaultsDraft.timeZone)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .onChange(of: defaultsDraft.timeZone) { _, _ in defaultsError = nil }
                        .accessibilityIdentifier("fugue-schedule-defaults-time-zone")
                }
                SSCardRule()
                defaultsRow("Idle Tab Close (h)", help: "Hours to keep a completed scheduler tab open while idle (0 disables auto-close).") {
                    numberField("12", text: $defaultsDraft.tabIdleCloseHours, identifier: "fugue-schedule-defaults-tab-idle-close-hours")
                }
                SSCardRule()
                defaultsRow("Max Run (h)", help: "Maximum runtime in hours before a scheduled run is marked timed out.") {
                    numberField("4", text: $defaultsDraft.maxRunHours, identifier: "fugue-schedule-defaults-max-run-hours")
                }
                SSCardRule()
                defaultsRow("Failure Alert", help: "Consecutive failures before sending an alert to the task's target chat (>= 1).") {
                    numberField("3", text: $defaultsDraft.failureAlertThreshold, identifier: "fugue-schedule-defaults-failure-alert-threshold")
                }
                SSCardRule()
                defaultsRow("Dedicated Workspace",
                            help: "Run scheduled agent tabs inside a dedicated Fugue workspace session without stealing focus.") {
                    Toggle(SL("Dedicated Workspace"), isOn: $defaultsDraft.useDedicatedWorkspace)
                        .labelsHidden()
                        .toggleStyle(SSSwitchToggleStyle())
                        .controlSize(.mini)
                        .onChange(of: defaultsDraft.useDedicatedWorkspace) { _, _ in defaultsError = nil }
                        .accessibilityIdentifier("fugue-schedule-defaults-dedicated-workspace")
                }
                SSCardRule()
                defaultsRow("Workspace Name",
                            help: "Session name for the dedicated scheduler workspace (leave blank for default, up to 60 characters).") {
                    TextField(SL("Scheduled Tasks"), text: $defaultsDraft.workspaceName)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: defaultsDraft.workspaceName) { _, _ in defaultsError = nil }
                        .accessibilityIdentifier("fugue-schedule-defaults-workspace-name")
                }
            }

            if let defaultsError {
                Text(defaultsError)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .accessibilityIdentifier("fugue-schedule-defaults-error")
            }

            SSCard {
                SSCardRow(vertical: 11) {
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(SL("Auto-update China Work Calendar"))
                            Text(calendarSummary)
                                .font(.system(size: 11))
                                .foregroundStyle(store.calendarAutoUpdate?.isError == true ? Color.red : Color.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("fugue-schedule-calendar-status")
                            if let status = store.calendarAutoUpdate, let detail = status.detailToDisplay {
                                Text(detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(status.isError ? Color.red : Color.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("fugue-schedule-calendar-detail")
                            }
                        }
                        Spacer(minLength: 6)
                        if checkingCalendars {
                            ProgressView().controlSize(.small)
                        } else {
                            Button(SL("Check Now")) {
                                checkingCalendars = true
                                Task {
                                    await store.reloadWorkCalendars(refresh: true)
                                    checkingCalendars = false
                                }
                            }
                            .fixedSize()
                            .accessibilityIdentifier("fugue-schedule-calendar-check-now")
                        }
                        Toggle(SL("Auto-update China Work Calendar"),
                               isOn: Binding(get: { (schedule["calendar_auto_update"] as? Bool) ?? true },
                                             set: { value in Task { await store.setFeishuSchedulePreference("calendar_auto_update", value) } }))
                            .labelsHidden()
                            .toggleStyle(SSSwitchToggleStyle())
                            .controlSize(.mini)
                            .disabled(store.busy.contains(.feishu))
                            .accessibilityIdentifier("fugue-schedule-calendar-auto-update")
                    }
                }
            }
        }
        .id("feishu-schedule-defaults")
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-schedule-defaults-section")
    }

    private var calendarSummary: String {
        guard let status = store.calendarAutoUpdate else { return SL("Reading Fugue Server's settings…") }
        let coverage = status.coverageEnd.flatMap { $0.isEmpty ? nil : $0 } ?? "-"
        let checked = status.lastCheckedAt.flatMap(Self.parseDate).map(Self.timestamp) ?? SL("Never")
        return SL(format: "Coverage through %@ · Last check: %@ (%@)", coverage, checked, Self.outcomeLabel(status.outcome))
    }

    static func outcomeLabel(_ outcome: String) -> String {
        switch outcome {
        case "up_to_date", "upToDate": return SL("Up to date")
        case "updated": return SL("Updated")
        case "not_published", "notPublished": return SL("Not published yet")
        case "failed": return SL("Check failed")
        case "validation_failed", "validationFailed": return SL("Validation failed")
        case "disabled": return SL("Disabled")
        default: return SL("Never checked")
        }
    }
}

// MARK: - Schedule Defaults as a draft

/// What the Schedule Defaults card edits before Apply (the Terminal's `FeishuScheduleDefaultsDraft`),
/// read from and written to the `schedule` part of the server's Feishu settings.
struct ScheduleDefaultsDraft: Equatable {
    struct Invalid: Error { let message: String }

    var targetIsGroup: Bool
    var targetGroupChatID: String
    var titleTemplate: String
    var timeZone: String
    var tabIdleCloseHours: String
    var maxRunHours: String
    var failureAlertThreshold: String
    var useDedicatedWorkspace: Bool
    var workspaceName: String

    static func hours(_ value: Double) -> String { value.rounded() == value ? String(Int(value)) : String(format: "%g", value) }

    init(schedule: [String: Any]) {
        let target = (schedule["default_target"] as? String) ?? "direct"
        targetIsGroup = target.hasPrefix("oc_")
        targetGroupChatID = targetIsGroup ? target : ""
        let template = (schedule["default_title_template"] as? String) ?? ""
        titleTemplate = template.isEmpty ? SchedulesPage.builtInTitleTemplate : template
        timeZone = (schedule["default_time_zone"] as? String) ?? ""
        tabIdleCloseHours = Self.hours((schedule["tab_idle_close_hours"] as? NSNumber)?.doubleValue ?? 12)
        maxRunHours = Self.hours((schedule["max_run_hours"] as? NSNumber)?.doubleValue ?? 4)
        failureAlertThreshold = String((schedule["failure_alert_threshold"] as? NSNumber)?.intValue ?? 3)
        useDedicatedWorkspace = (schedule["use_dedicated_workspace"] as? Bool) ?? false
        let name = (schedule["workspace_name"] as? String) ?? ""
        workspaceName = name.isEmpty ? SL("Scheduled Tasks") : name
    }

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    func isDirty(comparedTo saved: ScheduleDefaultsDraft) -> Bool {
        let name = trimmed(workspaceName)
        return targetIsGroup != saved.targetIsGroup
            || trimmed(targetGroupChatID) != saved.targetGroupChatID
            || trimmed(titleTemplate) != trimmed(saved.titleTemplate)
            || trimmed(timeZone) != saved.timeZone
            || trimmed(tabIdleCloseHours) != saved.tabIdleCloseHours
            || trimmed(maxRunHours) != saved.maxRunHours
            || trimmed(failureAlertThreshold) != saved.failureAlertThreshold
            || useDedicatedWorkspace != saved.useDedicatedWorkspace
            || (name.isEmpty ? SL("Scheduled Tasks") : name) != saved.workspaceName
    }

    /// The `schedule` patch Apply sends, or what is wrong, worded as the Terminal words it.
    func patch() -> Result<[String: Any], Invalid> {
        var out: [String: Any] = [:]
        if targetIsGroup {
            let chat = trimmed(targetGroupChatID)
            guard ScheduleValidation.isGroupChatID(chat) else {
                return .failure(Invalid(message: SL(format: "Group target chat ID must start with oc_: %@", chat)))
            }
            out["default_target"] = chat
        } else {
            out["default_target"] = "direct"
        }
        let template = trimmed(titleTemplate)
        guard !template.isEmpty else { return .failure(Invalid(message: SL("Global default title template cannot be empty."))) }
        if let error = ScheduleValidation.titleTemplateError(template) { return .failure(Invalid(message: error)) }
        out["default_title_template"] = template
        let zone = trimmed(timeZone)
        if zone.isEmpty || zone.lowercased() == "system" {
            out["default_time_zone"] = NSNull()
        } else {
            guard let valid = ScheduleValidation.timeZone(zone) else {
                return .failure(Invalid(message: ScheduleValidation.invalidTimeZone(zone)))
            }
            out["default_time_zone"] = valid
        }
        guard let idle = Double(trimmed(tabIdleCloseHours)), idle.isFinite, idle >= 0 else {
            return .failure(Invalid(message: SL("Tab idle close hours must be a non-negative number (0 disables auto-close).")))
        }
        out["tab_idle_close_hours"] = idle
        guard let maxRun = Double(trimmed(maxRunHours)), maxRun.isFinite, maxRun > 0 else {
            return .failure(Invalid(message: SL("Max run hours must be a positive number.")))
        }
        out["max_run_hours"] = maxRun
        guard let threshold = Int(trimmed(failureAlertThreshold)), threshold >= 1 else {
            return .failure(Invalid(message: SL("Failure alert threshold must be an integer greater than or equal to 1.")))
        }
        out["failure_alert_threshold"] = threshold
        out["use_dedicated_workspace"] = useDedicatedWorkspace
        // A name that is too long is refused, as the Terminal refuses it: never cut to fit.
        switch ScheduleValidation.workspaceName(workspaceName) {
        case .failure(let invalid): return .failure(invalid)
        case .success(let name): out["workspace_name"] = name ?? SL("Scheduled Tasks")
        }
        return .success(out)
    }
}

// MARK: - A group chat: typed `oc_…` or picked from the bot's groups

/// The Terminal's `FeishuScheduleGroupComboField`: a plain boxed field for the chat's id with a
/// menu of the bot's groups, and under it the group's name when it is known.
struct ScheduleGroupComboField: View {
    @Binding var chatID: String
    @ObservedObject var store: ServerSettingsStore
    let textFieldIdentifier: String

    private var groups: [FeishuChatDTO] { store.feishuChats.filter { $0.id.hasPrefix("oc_") } }

    private var caption: String? {
        let id = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        if let chat = store.feishuChats.first(where: { $0.id == id }), !chat.name.isEmpty { return SL(format: "Group: %@", chat.name) }
        return SL("Not found in discovered groups")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            SettingsBoxedField {
                HStack(spacing: 0) {
                    TextField("oc_…", text: $chatID)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, design: .monospaced))
                        .padding(.horizontal, 6)
                        .accessibilityIdentifier(textFieldIdentifier)

                    Rectangle()
                        .fill(Color.primary.opacity(0.10))
                        .frame(width: 1, height: 14)

                    Menu {
                        if groups.isEmpty {
                            Text(SL("No available groups"))
                        } else {
                            ForEach(groups) { chat in
                                Button { chatID = chat.id } label: { Text(chat.displayLabel) }
                            }
                        }
                        Divider()
                        Button { Task { await store.refreshFeishuChats() } } label: {
                            Label(SL("Refresh Groups"), systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(SL("Choose a dedicated group chat or enter an oc_ ID manually"))
                    .accessibilityIdentifier(textFieldIdentifier + "-picker")
                }
                .frame(minWidth: 140, maxWidth: .infinity, minHeight: 24, maxHeight: 24)
            }

            if let caption {
                Text(caption)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(textFieldIdentifier + "-name")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Adding and editing a task

final class ScheduleEditorModel: ObservableObject, Identifiable {
    enum TriggerKind: String, CaseIterable {
        case cron, once, interval

        /// The Terminal's names (`FeishuScheduleFormDraft.TriggerKind.label`).
        var label: String {
            switch self {
            case .cron: return "Cron"
            case .once: return "One-shot"
            case .interval: return "Interval"
            }
        }

        var placeholder: String {
            switch self {
            case .cron: return "0 9 * * 1-5"
            case .once: return "2026-12-15 09:00"
            case .interval: return "60"
            }
        }
    }

    enum TargetMode: String, CaseIterable {
        case inherit, direct, group

        var label: String {
            switch self {
            case .inherit: return "Inherit Default"
            case .direct: return "Direct Message"
            case .group: return "Dedicated Group"
            }
        }
    }

    /// `FeishuWorkCalendarRegistry.chinaCalendarID`.
    static let newTaskCalendarID = "cn"

    let id = UUID()
    let taskID: String?
    /// The task as it was, so an edit sends only what clears or changes.
    private let original: ScheduledTaskDTO?
    @Published var name: String
    @Published var prompt: String
    @Published var agent: String
    @Published var model: String
    @Published var effort: String
    @Published var workingDirectory: String
    @Published var triggerKind: TriggerKind
    @Published var cron: String
    @Published var timeZone: String
    /// The interval and the one-shot time as typed in the trigger's field.
    @Published var intervalText: String
    @Published var onceText: String
    @Published var calendarID: String
    @Published var calendarDayType: String
    @Published var targetMode: TargetMode
    @Published var targetGroupChatID: String
    @Published var titleTemplate: String
    @Published var notifyOnly: Bool
    @Published var preconditionEnabled: Bool
    @Published var preconditionScript: String
    @Published var silent: Bool
    @Published var missedAlert: Bool
    @Published var tabIdleCloseHours: String

    init(task: ScheduledTaskDTO? = nil, defaultAgent: String = "claude") {
        taskID = task?.id
        original = task
        name = task?.name ?? ""
        prompt = task?.prompt ?? ""
        agent = task?.agent ?? defaultAgent
        model = task?.model ?? ""
        effort = task?.effort ?? ""
        workingDirectory = task?.workingDirectory ?? "~"
        triggerKind = TriggerKind(rawValue: task?.trigger.type ?? "cron") ?? .cron
        cron = task?.trigger.expression ?? "0 9 * * 1-5"
        timeZone = task?.trigger.timeZoneID ?? ""
        intervalText = String(task?.trigger.minutes ?? 60)
        onceText = SchedulesPage.timestamp(task?.trigger.at.flatMap(SchedulesPage.parseDate) ?? Date().addingTimeInterval(3600))
        // A new task follows the China work calendar until told otherwise, as the Terminal's.
        calendarID = task.map { $0.calendarID ?? "" } ?? Self.newTaskCalendarID
        calendarDayType = task?.calendarDayType ?? "workday"
        let target = task?.target ?? "inherit"
        targetMode = target.hasPrefix("oc_") ? .group : target == "direct" ? .direct : .inherit
        targetGroupChatID = target.hasPrefix("oc_") ? target : ""
        titleTemplate = task?.titleTemplate ?? ""
        notifyOnly = task?.deliveryMode == "notifyOnly"
        preconditionEnabled = task?.precondition.map { $0.enabled ?? true } ?? false
        preconditionScript = task?.precondition?.script ?? ""
        silent = task?.silent ?? false
        missedAlert = task?.missedAlert ?? true
        tabIdleCloseHours = task?.tabIdleCloseHours.map { String(format: "%g", $0) } ?? ""
    }

    var minutes: Int {
        get { Int(trimmed(intervalText)) ?? 0 }
        set { intervalText = String(newValue) }
    }

    var once: Date {
        get { SchedulesPage.parseOnce(onceText) ?? Date() }
        set { onceText = SchedulesPage.timestamp(newValue) }
    }

    /// `inherit`, `direct` or the group's `oc_…`.
    var target: String {
        switch targetMode {
        case .inherit: return "inherit"
        case .direct: return "direct"
        case .group: return trimmed(targetGroupChatID)
        }
    }

    /// The trigger's field: the cron expression, the one-shot time or the interval's minutes.
    var triggerExpression: String {
        get {
            switch triggerKind {
            case .cron: return cron
            case .once: return onceText
            case .interval: return intervalText
            }
        }
        set {
            switch triggerKind {
            case .cron: cron = newValue
            case .once: onceText = newValue
            case .interval: intervalText = newValue
            }
        }
    }

    var trigger: ScheduledTaskDTO.Trigger {
        switch triggerKind {
        case .cron:
            let zone = timeZone.trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(type: "cron", expression: cron.trimmingCharacters(in: .whitespaces), timeZoneID: zone.isEmpty ? nil : zone)
        case .interval: return .init(type: "interval", minutes: max(1, minutes))
        case .once:
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return .init(type: "once", at: formatter.string(from: once))
        }
    }

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The fields as typed, for the host app's title preview.
    var titlePreviewRequest: ScheduleTitlePreviewRequest {
        ScheduleTitlePreviewRequest(taskID: taskID, name: name, prompt: prompt, agent: agent, triggerKind: triggerKind.rawValue,
                                    triggerExpression: triggerExpression, timeZone: timeZone, calendarID: calendarID,
                                    calendarDayType: calendarDayType, titleTemplate: titleTemplate)
    }

    /// The calendar only applies to repeating triggers.
    private var effectiveCalendar: String { triggerKind == .once ? "" : trimmed(calendarID) }

    /// `feishu.schedule.add`'s fields (the server's camelCase names).
    var fields: [String: Any] {
        var out: [String: Any] = [
            "name": trimmed(name),
            "prompt": prompt,
            "agent": agent,
            "workingDirectory": trimmed(workingDirectory),
            "trigger": trigger.json,
            "target": target.isEmpty ? "inherit" : target,
            "deliveryMode": notifyOnly ? "notifyOnly" : "launchAgent",
            "silent": silent,
            "missedAlert": missedAlert,
        ]
        if !trimmed(model).isEmpty { out["model"] = trimmed(model) }
        if !trimmed(effort).isEmpty { out["effort"] = trimmed(effort) }
        if !effectiveCalendar.isEmpty {
            out["calendarID"] = effectiveCalendar
            out["calendarDayType"] = calendarDayType
        }
        if !trimmed(titleTemplate).isEmpty { out["titleTemplate"] = trimmed(titleTemplate) }
        if !trimmed(preconditionScript).isEmpty {
            out["precondition"] = ["script": preconditionScript, "enabled": preconditionEnabled]
        }
        if let hours = Double(trimmed(tabIdleCloseHours)) { out["tabIdleCloseHours"] = max(0, hours) }
        return out
    }

    /// `feishu.schedule.update`'s patch: every field, with an emptied optional one cleared
    /// (model, effort, calendar, title template, precondition, idle tab hours).
    var patch: [String: Any] {
        var out = fields
        out["model"] = trimmed(model)
        out["effort"] = trimmed(effort)
        out["calendarID"] = effectiveCalendar
        out["calendarDayType"] = calendarDayType
        out["titleTemplate"] = trimmed(titleTemplate)
        if trimmed(preconditionScript).isEmpty {
            if original?.precondition != nil { out["precondition"] = "clear" } else { out.removeValue(forKey: "precondition") }
        } else {
            out["precondition"] = ["set": ["script": preconditionScript, "enabled": preconditionEnabled]]
        }
        if let hours = Double(trimmed(tabIdleCloseHours)) {
            out["tabIdleCloseHours"] = max(0, hours)
        } else if original?.tabIdleCloseHours != nil {
            out["tabIdleCloseHours"] = "clear"
        } else {
            out.removeValue(forKey: "tabIdleCloseHours")
        }
        return out
    }

    /// What keeps the task from being saved, worded as the Terminal's editor words it; nil when
    /// it can go to the server. The trigger, the precondition and the idle hours are checked as
    /// the Terminal's form checks them (`FeishuScheduleFormDraft`), then the prompt, the group
    /// and the title template as its scheduler does.
    var validationError: String? {
        if trimmed(name).isEmpty { return SL("Schedule name cannot be empty.") }
        switch triggerKind {
        case .cron:
            let zone = trimmed(timeZone)
            if !zone.isEmpty, ScheduleValidation.timeZone(zone) == nil { return ScheduleValidation.invalidTimeZone(zone) }
            if let error = ScheduleValidation.cronError(cron) { return error }
        case .interval:
            guard let minutes = Int(trimmed(intervalText)), minutes > 0 else {
                return SL("Interval must be a positive integer number of minutes.")
            }
            if let error = ScheduleValidation.intervalError(minutes: minutes) { return error }
        case .once:
            if SchedulesPage.parseOnce(onceText) == nil {
                return SL("One-shot time must be a valid date and time (for example 2026-12-15 09:00 or ISO 8601).")
            }
        }
        if preconditionEnabled, trimmed(preconditionScript).isEmpty { return SL("Precondition script cannot be empty.") }
        if !notifyOnly, !trimmed(tabIdleCloseHours).isEmpty {
            guard let hours = Double(trimmed(tabIdleCloseHours)), hours.isFinite, hours >= 0 else {
                return SL("Tab idle close hours must be a non-negative number (0 disables auto-close).")
            }
        }
        if trimmed(prompt).isEmpty { return SL("Schedule prompt cannot be empty.") }
        if targetMode == .group, !ScheduleValidation.isGroupChatID(targetGroupChatID) {
            return SL(format: "Group target chat ID must start with oc_: %@", trimmed(targetGroupChatID))
        }
        if !trimmed(titleTemplate).isEmpty, let error = ScheduleValidation.titleTemplateError(trimmed(titleTemplate)) { return error }
        return nil
    }
}

/// The task editor, laid out as the Terminal's (`FeishuScheduleTaskFormSheet`): FugueSettingsUI's
/// sheet header, titled groups of label/control rows, Cancel and Create Task / Save at the bottom.
struct ScheduleEditorSheet: View {
    @ObservedObject var model: ScheduleEditorModel
    @ObservedObject var store: ServerSettingsStore
    let done: () -> Void
    /// The sheet's height; the form scrolls inside it (renders give it room for every field).
    var height: CGFloat = 680
    @Environment(\.serverSettingsHosting) private var hosting
    @State private var saving = false
    @State private var formError: String?

    private var schedule: [String: Any] { store.feishuConfig?.schedule ?? [:] }
    private var defaultTimeZone: String {
        let zone = (schedule["default_time_zone"] as? String) ?? ""
        return zone.isEmpty ? TimeZone.current.identifier : zone
    }
    private var defaultTitleTemplate: String {
        let template = (schedule["default_title_template"] as? String) ?? ""
        return template.isEmpty ? SchedulesPage.builtInTitleTemplate : template
    }
    private var defaultIdleHours: String {
        ScheduleDefaultsDraft.hours((schedule["tab_idle_close_hours"] as? NSNumber)?.doubleValue ?? 12)
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsSheetHeader(symbol: model.taskID == nil ? "calendar.badge.plus" : "pencil",
                                title: SL(model.taskID == nil ? "New Scheduled Task" : "Edit Scheduled Task"),
                                subtitle: model.taskID.map { String($0.prefix(8)) })
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    SettingsFormSection(title: "Task & Execution") {
                        SettingsFormRow(label: "Name") {
                            TextField(SL("Task name"), text: $model.name)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12))
                                .accessibilityIdentifier("fugue-schedule-form-name")
                        }
                        SettingsFormRow(label: "Delivery Mode") {
                            Picker("", selection: $model.notifyOnly) {
                                Text(SL("Launch Agent Session")).tag(false)
                                Text(SL("Reminder Card Only")).tag(true)
                            }
                            .labelsHidden()
                            .accessibilityIdentifier("fugue-schedule-form-delivery-mode")
                        }
                        if !model.notifyOnly {
                            SettingsFormRow(label: "Agent") {
                                Picker("", selection: $model.agent) {
                                    ForEach(FeishuPage.launcherAgents, id: \.id) { Text(verbatim: $0.label).tag($0.id) }
                                    if !FeishuPage.launcherAgents.contains(where: { $0.id == model.agent }) {
                                        Text(verbatim: model.agent).tag(model.agent)
                                    }
                                }
                                .labelsHidden()
                                .accessibilityIdentifier("fugue-schedule-form-agent")
                            }
                            HStack(spacing: 10) {
                                SettingsFormRow(label: "Model", labelWidth: 120) {
                                    TextField(SL("Optional"), text: $model.model)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 12, design: .monospaced))
                                        .accessibilityIdentifier("fugue-schedule-form-model")
                                }
                                SettingsFormRow(label: "Effort", labelWidth: 52) {
                                    TextField(SL("Optional"), text: $model.effort)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 12, design: .monospaced))
                                        .accessibilityIdentifier("fugue-schedule-form-effort")
                                }
                                .frame(width: 170)
                            }
                            SettingsFormRow(label: "Working Directory") {
                                TextField("~", text: $model.workingDirectory)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                    .accessibilityIdentifier("fugue-schedule-form-cwd")
                            }
                        }
                    }

                    SettingsFormSection(title: "Schedule") {
                        SettingsFormRow(label: "Trigger") {
                            HStack(spacing: 8) {
                                Picker("", selection: $model.triggerKind) {
                                    ForEach(ScheduleEditorModel.TriggerKind.allCases, id: \.self) { Text(SL($0.label)).tag($0) }
                                }
                                .labelsHidden()
                                .fixedSize()
                                .accessibilityIdentifier("fugue-schedule-form-trigger-kind")
                                TextField(model.triggerKind.placeholder, text: $model.triggerExpression)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                    .accessibilityIdentifier("fugue-schedule-form-trigger-expr")
                            }
                        }
                        if model.triggerKind == .cron {
                            SettingsFormRow(label: "Time Zone") {
                                TextField(SL(format: "Leave blank to use default (%@)", defaultTimeZone), text: $model.timeZone)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                    .accessibilityIdentifier("fugue-schedule-form-time-zone")
                            }
                        }
                        if model.triggerKind != .once {
                            SettingsFormRow(label: "Work Calendar") {
                                HStack(spacing: 8) {
                                    Picker("", selection: $model.calendarID) {
                                        Text(SL("No calendar")).tag("")
                                        ForEach(store.workCalendars) { Text(verbatim: $0.label).tag($0.id) }
                                        if !model.calendarID.isEmpty, !store.workCalendars.contains(where: { $0.id == model.calendarID }) {
                                            Text(verbatim: model.calendarID).tag(model.calendarID)
                                        }
                                    }
                                    .labelsHidden()
                                    .accessibilityIdentifier("fugue-schedule-form-calendar")
                                    if !model.calendarID.isEmpty {
                                        Picker("", selection: $model.calendarDayType) {
                                            Text(SL("Workday")).tag("workday")
                                            Text(SL("Rest day")).tag("restday")
                                        }
                                        .labelsHidden()
                                        .frame(width: 108)
                                        .accessibilityIdentifier("fugue-schedule-form-day-type")
                                    }
                                }
                            }
                        }
                    }

                    SettingsFormSection(title: "Delivery Target & Title") {
                        SettingsFormRow(label: "Target") {
                            VStack(alignment: .leading, spacing: 6) {
                                Picker("", selection: $model.targetMode) {
                                    ForEach(ScheduleEditorModel.TargetMode.allCases, id: \.self) { Text(SL($0.label)).tag($0) }
                                }
                                .labelsHidden()
                                .fixedSize()
                                .accessibilityIdentifier("fugue-schedule-form-target-mode")
                                if model.targetMode == .group {
                                    ScheduleGroupComboField(chatID: $model.targetGroupChatID, store: store,
                                                            textFieldIdentifier: "fugue-schedule-form-target-group")
                                }
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            SettingsFormRow(label: "Title Template") {
                                TextField(SL(format: "Leave blank to use default (%@)", defaultTitleTemplate), text: $model.titleTemplate)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                    .accessibilityIdentifier("fugue-schedule-form-title-template")
                            }
                            // The host app renders title templates (the Terminal: "Next title
                            // preview: …"), under the field, past the labels' column.
                            if let preview = hosting.scheduleTaskTitlePreview {
                                HStack(spacing: 10) {
                                    Color.clear.frame(width: 120, height: 1)
                                    preview(model.titlePreviewRequest)
                                }
                            }
                        }
                    }

                    SettingsFormSection(title: "Prompt") {
                        editor($model.prompt, placeholder: SL("Prompt or reminder message"), font: .system(size: 12), minHeight: 168, maxHeight: 240)
                            .accessibilityIdentifier("fugue-schedule-form-prompt")
                    }

                    SettingsFormSection(title: "Precondition") {
                        switchRow("Enable precondition script", detail: "Runs only when script output is exactly 1; any other output skips silently.",
                                  isOn: $model.preconditionEnabled, identifier: "fugue-schedule-form-precondition-enabled")
                        // The script's sample is fainter than the prompt's placeholder, as the Terminal's.
                        editor($model.preconditionScript, placeholder: "#!/bin/bash\necho 1", placeholderOpacity: 0.6,
                               font: .system(size: 11.5, design: .monospaced),
                               minHeight: 108, maxHeight: 180)
                            .accessibilityIdentifier("fugue-schedule-form-precondition-script")
                    }

                    SettingsFormSection(title: "Runtime Options") {
                        switchRow("Missed execution alert", detail: "Send a Feishu alert card when a recurring trigger misses its catch-up window.",
                                  isOn: $model.missedAlert, identifier: "fugue-schedule-form-missed-alert")
                        if !model.notifyOnly {
                            switchRow("Silent execution", detail: "Do not post startup cards; only post when the agent calls fugue feishu send.",
                                      isOn: $model.silent, identifier: "fugue-schedule-form-silent")
                            SettingsFormRow(label: "Idle Tab Close (h)") {
                                HStack(spacing: 8) {
                                    TextField(SL(format: "Default (%@h)", defaultIdleHours), text: $model.tabIdleCloseHours)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 12, design: .monospaced))
                                        .frame(width: 140)
                                        .accessibilityIdentifier("fugue-schedule-form-tab-idle-close-hours")
                                    Text(SL("Leave blank for default; 0 disables auto-close"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            HStack(alignment: .center, spacing: 10) {
                if let error = formError ?? store.errors[.feishuSchedules] {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("fugue-schedule-form-error")
                }
                Spacer(minLength: 8)
                Button(SL("Cancel"), action: done)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("fugue-schedule-form-cancel")
                Button(SL(model.taskID == nil ? "Create Task" : "Save")) { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving)
                    .accessibilityIdentifier("fugue-schedule-form-save")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .font(.system(size: 13))
        .serverSettingsSheetButtons()
        .environment(\.settingsLocalizer, .serverSettings)
        .environment(\.locale, ServerSettingsLocalization.language.locale)
        .frame(width: 600, height: height)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-schedule-form")
        .onAppear { store.errors[.feishuSchedules] = nil }
        .task { if store.feishuChats.isEmpty { await store.refreshFeishuChats() } }
    }

    /// A switch row of the editor: title, a secondary line, the Settings switch.
    private func switchRow(_ title: String, detail: String, isOn: Binding<Bool>, identifier: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(SL(title))
                Text(SL(detail))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle(SL(title), isOn: isOn)
                .labelsHidden()
                .toggleStyle(SSSwitchToggleStyle())
                .controlSize(.mini)
                .accessibilityIdentifier(identifier)
        }
    }

    /// A multi-line text box with its placeholder, drawn as the Terminal editor's.
    private func editor(_ text: Binding<String>, placeholder: String, placeholderOpacity: Double = 0.7, font: Font, minHeight: CGFloat,
                        maxHeight: CGFloat) -> some View {
        SettingsBoxedField {
            ZStack(alignment: .topLeading) {
                TextEditor(text: text)
                    .font(font)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: minHeight, maxHeight: maxHeight)
                if text.wrappedValue.isEmpty {
                    Text(verbatim: placeholder)
                        .font(font)
                        .foregroundStyle(.secondary.opacity(placeholderOpacity))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func save() {
        formError = model.validationError
        guard formError == nil else { return }
        saving = true
        Task {
            let ok: Bool
            if let id = model.taskID {
                ok = await store.updateScheduledTask(id: id, patch: model.patch)
            } else {
                ok = await store.addScheduledTask(model.fields)
            }
            saving = false
            if ok { done() }
        }
    }
}

// MARK: - A task's runs

/// "Schedule Run History", as the Terminal's `FeishuScheduleTaskRunsSheet`: the task's recent
/// runs from the server's ledger (`schedule.runs`), newest first.
struct ScheduleRunsSheet: View {
    @ObservedObject var store: ServerSettingsStore
    let task: ScheduledTaskDTO
    let done: () -> Void
    /// Runs to show at once (renders); nil reads them from the server.
    var preloaded: [ScheduleRunDTO]?
    /// How often the runs are read again while the sheet is open.
    var refreshInterval: TimeInterval = ScheduleRunsSheet.defaultRefreshInterval
    @State private var runs: [ScheduleRunDTO] = []

    static let defaultRefreshInterval: TimeInterval = 3

    private var shown: [ScheduleRunDTO] { preloaded ?? runs }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(SL("Schedule Run History"))
                        .font(.system(size: 14, weight: .semibold))
                    Text(verbatim: "\(task.name) (\(task.id.prefix(8)))")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(verbatim: "\(shown.count)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            Divider()

            if shown.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text(SL("No scheduled task runs recorded yet."))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(shown) { run in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    let color = SchedulesPage.outcomeColor(run.outcome)
                                    Text(SchedulesPage.runOutcomeLabel(run.outcome))
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(color)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(color.opacity(0.12), in: Capsule())
                                    if let number = run.runNumber {
                                        Text(verbatim: "#\(number)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(SL(run.triggerKind == "manual" ? "Manual" : "Scheduled"))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(verbatim: run.startedAt.map(SchedulesPage.timestamp) ?? "")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                if let completed = run.completedAt {
                                    Text(SL(format: "Completed at %@", SchedulesPage.timestamp(completed)))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                                if !run.detail.isEmpty {
                                    Text(run.detail)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.primary.opacity(0.85))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
                        }
                    }
                    .padding(16)
                }
            }

            Divider()

            HStack {
                Spacer()
                Button(SL("Close"), action: done)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("fugue-schedule-runs-close")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 460)
        .serverSettingsSheetButtons()
        .environment(\.settingsLocalizer, .serverSettings)
        .environment(\.locale, ServerSettingsLocalization.language.locale)
        .accessibilityIdentifier("fugue-schedule-runs-sheet")
        // Live, as the Terminal's sheet: read on opening, then again every few seconds until the
        // sheet closes (SwiftUI cancels the task with the view).
        .task {
            guard preloaded == nil else { return }
            await Self.follow(every: refreshInterval) {
                if let latest = await store.readScheduledTaskRuns(id: task.id, limit: 30), latest != runs { runs = latest }
            }
        }
    }

    /// Runs `read` now and then every `interval` seconds until the task it runs in is cancelled.
    static func follow(every interval: TimeInterval, _ read: @MainActor () async -> Void) async {
        while !Task.isCancelled {
            await read()
            do {
                try await Task.sleep(nanoseconds: UInt64(max(0.05, interval) * 1_000_000_000))
            } catch {
                return
            }
        }
    }
}
