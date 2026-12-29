import Foundation
import FugueControlProtocol

// MARK: - Feishu `/schedule` Slash Command Parser & Handler

extension FeishuBridgeSlashHandlers {
    struct ParsedScheduleAdd: Equatable, Sendable {
        var name: String
        var trigger: FeishuScheduleTrigger
        var calendarID: String?
        var calendarDayType: FeishuCalendarDayType
        var agent: FeishuLauncherAgent
        var model: String?
        var effort: String?
        var workingDirectory: String
        var prompt: String
        var targetChatID: String?
        var target: FeishuScheduleTarget?
        var deliveryMode: FeishuScheduledTask.DeliveryMode
        var titleTemplate: String?
        var precondition: FeishuSchedulePrecondition?
        var silent: Bool
        var missedAlert: Bool = true
        var tabIdleCloseHours: Double?
    }

    struct ParsedScheduleUpdate: Equatable, Sendable {
        var idOrName: String
        var patch: FeishuScheduledTaskPatch
    }

    enum ScheduleCommandParseError: LocalizedError, Equatable, Sendable {
        case showUsage
        case message(String)

        var errorDescription: String? {
            switch self {
            case .showUsage:
                return nil
            case .message(let text):
                return text
            }
        }
    }

    /// Handles owner-only `/schedule` commands from Feishu (DM, group, or bound thread).
    func handleScheduleCommand(
        _ rawArgs: String,
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?,
        engine: FeishuScheduleEngine
    ) async {
        let trimmed = rawArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = Self.tokenizeShellStyle(trimmed)
        let sub = tokens.first?.lowercased() ?? "list"
        let rest = Array(tokens.dropFirst())

        switch sub {
        case "", "list", "ls":
            await postScheduleListCard(engine: engine, msg: msg, binding: binding)

        case "show", "get", "inspect":
            let query = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                await postScheduleUsageCard(msg: msg, binding: binding)
                return
            }
            await postScheduleShowCard(query: query, engine: engine, msg: msg, binding: binding)

        case "calendars", "cal":
            let refresh = rest.contains("--refresh")
            let dateArg = rest.first(where: { $0 != "--refresh" })
            let checkDate: Date
            if let rawDate = dateArg, FeishuWorkCalendarDefinition.isValidISODate(rawDate),
               let parsed = FeishuScheduleTrigger.parseOnceDate("\(rawDate)T09:00:00+08:00") {
                checkDate = parsed
            } else {
                checkDate = engine.now()
            }
            if refresh {
                _ = await engine.refreshWorkCalendars()
            }
            await postCalendarsCard(engine: engine, checkDate: checkDate, msg: msg, binding: binding)

        case "runs", "history":
            let filterID = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            await postScheduleRunsCard(
                engine: engine,
                taskFilter: filterID.isEmpty ? nil : filterID,
                msg: msg,
                binding: binding
            )

        case "pause", "disable", "stop":
            let query = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                await postScheduleUsageCard(msg: msg, binding: binding)
                return
            }
            guard let updated = engine.setPaused(true, idOrName: query) else {
                await postScheduleNotFound(query: query, msg: msg, binding: binding)
                return
            }
            await postStatusReply(
                title: "⏸ \(L("Schedule Paused"))",
                tagText: L("Paused"),
                tagColor: "neutral",
                bodyMarkdown: "**\(FeishuStreamingCardBuilder.escapeMarkdownInline(updated.name))** (`\(updated.shortID)`)",
                msg: msg,
                binding: binding
            )

        case "resume", "enable", "start":
            let query = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                await postScheduleUsageCard(msg: msg, binding: binding)
                return
            }
            guard let updated = engine.setPaused(false, idOrName: query) else {
                await postScheduleNotFound(query: query, msg: msg, binding: binding)
                return
            }
            let nextText = updated.nextRunAt.map(FeishuScheduleTrigger.formatLocalTimestamp) ?? L("None")
            await postStatusReply(
                title: "▶️ \(L("Schedule Resumed"))",
                tagText: L("Active"),
                tagColor: "green",
                bodyMarkdown: "**\(FeishuStreamingCardBuilder.escapeMarkdownInline(updated.name))** (`\(updated.shortID)`)\n\(L("Next run")): `\(nextText)`",
                msg: msg,
                binding: binding
            )

        case "delete", "rm", "remove":
            let query = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                await postScheduleUsageCard(msg: msg, binding: binding)
                return
            }
            guard let removed = engine.deleteTask(idOrName: query) else {
                await postScheduleNotFound(query: query, msg: msg, binding: binding)
                return
            }
            await postStatusReply(
                title: "🗑 \(L("Schedule Deleted"))",
                tagText: L("Deleted"),
                tagColor: "neutral",
                bodyMarkdown: "**\(FeishuStreamingCardBuilder.escapeMarkdownInline(removed.name))** (`\(removed.shortID)`)",
                msg: msg,
                binding: binding
            )

        case "run", "trigger":
            var skipPrecondition = false
            var queryParts: [String] = []
            for tok in rest {
                if tok == "--skip-precondition" {
                    skipPrecondition = true
                } else {
                    queryParts.append(tok)
                }
            }
            let query = queryParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                await postScheduleUsageCard(msg: msg, binding: binding)
                return
            }
            guard let record = await engine.runTaskNow(idOrName: query, skipPrecondition: skipPrecondition) else {
                await postScheduleNotFound(query: query, msg: msg, binding: binding)
                return
            }
            let tagColor: String
            switch record.outcome {
            case .completed:
                tagColor = "green"
            case .dispatched:
                tagColor = "blue"
            case .skippedCalendar, .skippedPrecondition, .skippedOverlap:
                tagColor = "neutral"
            case .missed:
                tagColor = "orange"
            case .failed, .timedOut, .interrupted:
                tagColor = "red"
            }
            await postStatusReply(
                title: "⚡️ \(L("Manual Schedule Run"))",
                tagText: record.outcome.localizedLabel,
                tagColor: tagColor,
                bodyMarkdown: "**\(FeishuStreamingCardBuilder.escapeMarkdownInline(record.taskName))** · \(FeishuStreamingCardBuilder.escapeMarkdownInline(record.detail))",
                msg: msg,
                binding: binding
            )

        case "add", "create", "new":
            await handleScheduleAdd(rest, msg: msg, binding: binding, engine: engine)

        case "update", "edit":
            await handleScheduleUpdate(rest, msg: msg, binding: binding, engine: engine)

        default:
            await postScheduleUsageCard(msg: msg, binding: binding)
        }
    }

    private func postScheduleNotFound(
        query: String,
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?
    ) async {
        await postStatusReply(
            title: "⏰ \(L("Scheduled Tasks"))",
            tagText: L("Not Found"),
            tagColor: "orange",
            bodyMarkdown: L(format: "No scheduled task matched `%@`.", query),
            msg: msg,
            binding: binding
        )
    }

    // MARK: - `/schedule add`

    private func handleScheduleAdd(
        _ tokens: [String],
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?,
        engine: FeishuScheduleEngine
    ) async {
        let defaultAgent = FeishuLauncherAgent(rawValue: env.preferences().defaultLauncherAgent) ?? .claude
        let parsed: ParsedScheduleAdd
        do {
            parsed = try Self.parseScheduleAddCommand(tokens, defaultAgent: defaultAgent)
        } catch ScheduleCommandParseError.showUsage {
            await postScheduleUsageCard(msg: msg, binding: binding)
            return
        } catch {
            await postStatusReply(
                title: "⏰ \(L("Invalid Schedule"))",
                tagText: L("Error"),
                tagColor: "red",
                bodyMarkdown: FeishuStreamingCardBuilder.escapeMarkdownInline(error.localizedDescription),
                msg: msg,
                binding: binding
            )
            return
        }

        do {
            let task = try engine.addTask(
                name: parsed.name,
                trigger: parsed.trigger,
                calendarID: parsed.calendarID,
                calendarDayType: parsed.calendarDayType,
                agent: parsed.agent,
                model: parsed.model,
                effort: parsed.effort,
                workingDirectory: parsed.workingDirectory,
                prompt: parsed.prompt,
                targetChatID: parsed.targetChatID,
                target: parsed.target,
                deliveryMode: parsed.deliveryMode,
                titleTemplate: parsed.titleTemplate,
                precondition: parsed.precondition,
                silent: parsed.silent,
                missedAlert: parsed.missedAlert,
                tabIdleCloseHours: parsed.tabIdleCloseHours
            )
            let prefs = env.preferences()
            let targetLabel = FeishuScheduleDisplayHelpers.targetDisplayText(
                target: task.target,
                defaultTarget: prefs.scheduleDefaultTarget,
                discoveredChats: env.discoveredChats()
            )
            let taskTZ = engine.runtimeTimeZoneIdentifier(for: task)
            var lines: [String] = [
                "**\(FeishuStreamingCardBuilder.escapeMarkdownInline(task.name))** (`\(task.shortID)`)",
                "• \(L("Schedule")): `\(task.trigger.displaySummary)`",
                "• \(L("Time Zone")): `\(taskTZ)`"
            ]
            if let cal = task.calendarID {
                lines.append("• \(L("Work Calendar")): `\(cal)` (\(task.calendarDayType.label))")
            }
            lines.append("• \(L("Target")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(targetLabel))")
            if let next = task.nextRunAt {
                lines.append("• \(L("Next run")): `\(FeishuScheduleTrigger.formatLocalTimestamp(next))`")
                let previewTitle = FeishuScheduleTitleTemplate.preview(
                    for: task,
                    nextRunAt: next,
                    defaultTemplate: prefs.scheduleDefaultTitleTemplate,
                    defaultTimeZoneID: prefs.scheduleDefaultTimeZone,
                    systemTimeZone: engine.systemTimeZoneProvider(),
                    nextRunNumber: engine.nextDispatchedRunNumber(for: task.id)
                )
                lines.append("• \(L("Next title preview")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(previewTitle))")
            }
            let modeLabel = (task.deliveryMode == .launchAgent) ? task.agent.displayName : L("Reminder Card Only")
            lines.append("• \(L("Mode")): \(modeLabel)")
            if task.silent {
                lines.append("• \(L("Silent")): \(L("Enabled"))")
            }
            if !task.missedAlert {
                lines.append("• \(L("Missed Alert")): \(L("Disabled"))")
            }
            if let pre = task.precondition {
                lines.append("• \(L("Precondition")): \(pre.enabled ? L("Enabled") : L("Disabled"))")
            }
            await postStatusReply(
                title: "⏰ \(L("Scheduled Task Created"))",
                tagText: L("Active"),
                tagColor: "green",
                bodyMarkdown: lines.joined(separator: "\n"),
                msg: msg,
                binding: binding
            )
        } catch {
            await postStatusReply(
                title: "⏰ \(L("Invalid Schedule"))",
                tagText: L("Error"),
                tagColor: "red",
                bodyMarkdown: FeishuStreamingCardBuilder.escapeMarkdownInline(error.localizedDescription),
                msg: msg,
                binding: binding
            )
        }
    }

    // MARK: - `/schedule update`

    private func handleScheduleUpdate(
        _ tokens: [String],
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?,
        engine: FeishuScheduleEngine
    ) async {
        let parsed: ParsedScheduleUpdate
        do {
            parsed = try Self.parseScheduleUpdateCommand(tokens)
        } catch ScheduleCommandParseError.showUsage {
            await postScheduleUsageCard(msg: msg, binding: binding)
            return
        } catch {
            await postStatusReply(
                title: "⏰ \(L("Invalid Schedule"))",
                tagText: L("Error"),
                tagColor: "red",
                bodyMarkdown: FeishuStreamingCardBuilder.escapeMarkdownInline(error.localizedDescription),
                msg: msg,
                binding: binding
            )
            return
        }

        do {
            let updated = try engine.updateTask(idOrName: parsed.idOrName, patch: parsed.patch)
            let prefs = env.preferences()
            let targetLabel = FeishuScheduleDisplayHelpers.targetDisplayText(
                target: updated.target,
                defaultTarget: prefs.scheduleDefaultTarget,
                discoveredChats: env.discoveredChats()
            )
            let updatedTZ = engine.runtimeTimeZoneIdentifier(for: updated)
            var lines: [String] = [
                "**\(FeishuStreamingCardBuilder.escapeMarkdownInline(updated.name))** (`\(updated.shortID)`)",
                "• \(L("Schedule")): `\(updated.trigger.displaySummary)`",
                "• \(L("Time Zone")): `\(updatedTZ)`",
                "• \(L("Target")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(targetLabel))"
            ]
            if let next = updated.nextRunAt {
                lines.append("• \(L("Next run")): `\(FeishuScheduleTrigger.formatLocalTimestamp(next))`")
                let previewTitle = FeishuScheduleTitleTemplate.preview(
                    for: updated,
                    nextRunAt: next,
                    defaultTemplate: prefs.scheduleDefaultTitleTemplate,
                    defaultTimeZoneID: prefs.scheduleDefaultTimeZone,
                    systemTimeZone: engine.systemTimeZoneProvider(),
                    nextRunNumber: engine.nextDispatchedRunNumber(for: updated.id)
                )
                lines.append("• \(L("Next title preview")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(previewTitle))")
            }
            await postStatusReply(
                title: "✏️ \(L("Schedule Updated"))",
                tagText: L("Updated"),
                tagColor: "green",
                bodyMarkdown: lines.joined(separator: "\n"),
                msg: msg,
                binding: binding
            )
        } catch FeishuScheduleEngine.LocalScheduleError.taskNotFound(let query) {
            await postScheduleNotFound(query: query, msg: msg, binding: binding)
        } catch {
            await postStatusReply(
                title: "⏰ \(L("Invalid Schedule"))",
                tagText: L("Error"),
                tagColor: "red",
                bodyMarkdown: FeishuStreamingCardBuilder.escapeMarkdownInline(error.localizedDescription),
                msg: msg,
                binding: binding
            )
        }
    }

    // MARK: - Pure Flag Parsers for `/schedule add` & `/schedule update`

    private nonisolated static func splitLongFlag(_ token: String) -> (flag: String, inlineValue: String?) {
        if token.hasPrefix("--"), let eq = token.firstIndex(of: "=") {
            return (String(token[..<eq]), String(token[token.index(after: eq)...]))
        }
        return (token, nil)
    }

    private nonisolated static func parseBoolFlagValue(_ raw: String, flag: String) throws -> Bool {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "yes", "on": return true
        case "false", "0", "no", "off": return false
        default:
            throw ScheduleCommandParseError.message(
                L(format: "%@ expects true or false.", flag)
            )
        }
    }

    private nonisolated static func parseDeliveryModeFlagValue(_ raw: String) throws -> FeishuScheduledTask.DeliveryMode {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "launch", "launchagent": return .launchAgent
        case "notify", "notifyonly": return .notifyOnly
        default:
            throw ScheduleCommandParseError.message(L("--mode must be launch or notify."))
        }
    }

    nonisolated static func parseScheduleAddCommand(
        _ tokens: [String],
        defaultAgent: FeishuLauncherAgent = .claude
    ) throws -> ParsedScheduleAdd {
        var cronExpr: String?
        var explicitTimeZone: String?
        var onceAt: Date?
        var intervalMinutes: Int?
        var triggerFlagCount = 0
        var calendarID: String?
        var dayType: FeishuCalendarDayType = .workday
        var agent = defaultAgent
        var model: String?
        var effort: String?
        var cwd = "~"
        var name = ""
        var deliveryMode: FeishuScheduledTask.DeliveryMode = .launchAgent
        var sawMode = false
        var sawNotify = false
        var targetChatID: String?
        var rawTarget: String?
        var titleTemplate: String?
        var preconditionScript: String?
        var preconditionEnabled: Bool?
        var silent = false
        var sawSilent = false
        var sawNoSilent = false
        var missedAlert = true
        var tabIdleCloseHours: Double?
        var explicitPrompt: String?
        var promptParts: [String] = []

        var i = 0
        var inPromptRest = false

        func nextVal(flag: String, inline: String?) throws -> String {
            if let inline { return inline }
            guard i + 1 < tokens.count else {
                throw ScheduleCommandParseError.message(L(format: "Option %@ is missing its value.", flag))
            }
            i += 1
            return tokens[i]
        }

        while i < tokens.count {
            let tok = tokens[i]
            if inPromptRest {
                promptParts.append(tok)
                i += 1
                continue
            }
            if tok == "--" {
                inPromptRest = true
                i += 1
                continue
            }

            let (flagName, inlineVal) = splitLongFlag(tok)
            switch flagName {
            case "--prompt-file", "--precondition-file":
                throw ScheduleCommandParseError.message(
                    L(format: "%@ is not supported in Feishu chat; pass quoted text inline instead.", flagName)
                )
            case "--no-precondition":
                throw ScheduleCommandParseError.message(L("--no-precondition only applies to /schedule update."))
            case "--cron":
                cronExpr = try nextVal(flag: flagName, inline: inlineVal)
                triggerFlagCount += 1
            case "--at", "--once":
                let raw = try nextVal(flag: flagName, inline: inlineVal)
                guard let parsed = FeishuScheduleTrigger.parseOnceDate(raw) else {
                    throw ScheduleCommandParseError.message(
                        L(format: "Invalid date/time for %@: %@", flagName, raw)
                    )
                }
                onceAt = parsed
                triggerFlagCount += 1
            case "--every", "--interval":
                let raw = try nextVal(flag: flagName, inline: inlineVal)
                guard let mins = Int(raw), mins > 0 else {
                    throw ScheduleCommandParseError.message(L("--every expects a positive integer number of minutes."))
                }
                intervalMinutes = mins
                triggerFlagCount += 1
            case "--tz", "--time-zone":
                let rawTZ = try nextVal(flag: flagName, inline: inlineVal)
                guard let validTZ = FugueScheduleTimeZone.validatedIdentifier(rawTZ) else {
                    throw ScheduleCommandParseError.message(
                        L(format: "Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore).", rawTZ)
                    )
                }
                explicitTimeZone = validTZ
            case "--cal", "--calendar":
                calendarID = try nextVal(flag: flagName, inline: inlineVal)
            case "--day", "--day-type":
                let raw = try nextVal(flag: flagName, inline: inlineVal)
                guard let parsed = FeishuCalendarDayType(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                    throw ScheduleCommandParseError.message(L("--day must be workday or restday."))
                }
                dayType = parsed
            case "--agent":
                let raw = try nextVal(flag: flagName, inline: inlineVal)
                guard let parsed = resolveLauncherAgent(raw) else {
                    throw ScheduleCommandParseError.message(L(format: "Unknown agent: %@", raw))
                }
                agent = parsed
            case "--model":
                model = try nextVal(flag: flagName, inline: inlineVal)
            case "--effort":
                effort = try nextVal(flag: flagName, inline: inlineVal)
            case "--cwd":
                cwd = try nextVal(flag: flagName, inline: inlineVal)
            case "--name":
                name = try nextVal(flag: flagName, inline: inlineVal)
            case "--prompt":
                explicitPrompt = try nextVal(flag: flagName, inline: inlineVal)
            case "--mode":
                guard !sawNotify else {
                    throw ScheduleCommandParseError.message(L("--mode and --notify cannot be combined."))
                }
                deliveryMode = try parseDeliveryModeFlagValue(try nextVal(flag: flagName, inline: inlineVal))
                sawMode = true
            case "--notify":
                guard inlineVal == nil else {
                    throw ScheduleCommandParseError.message(L("--notify does not take a value."))
                }
                guard !sawMode else {
                    throw ScheduleCommandParseError.message(L("--mode and --notify cannot be combined."))
                }
                deliveryMode = .notifyOnly
                sawNotify = true
            case "--chat":
                targetChatID = try nextVal(flag: flagName, inline: inlineVal)
            case "--target":
                rawTarget = try nextVal(flag: flagName, inline: inlineVal)
            case "--title":
                titleTemplate = try nextVal(flag: flagName, inline: inlineVal)
            case "--precondition":
                preconditionScript = try nextVal(flag: flagName, inline: inlineVal)
            case "--precondition-enabled":
                preconditionEnabled = try parseBoolFlagValue(
                    try nextVal(flag: flagName, inline: inlineVal),
                    flag: "--precondition-enabled"
                )
            case "--silent":
                guard inlineVal == nil else {
                    throw ScheduleCommandParseError.message(L("--silent does not take a value."))
                }
                guard !sawNoSilent else {
                    throw ScheduleCommandParseError.message(L("--silent and --no-silent cannot be combined."))
                }
                silent = true
                sawSilent = true
            case "--no-silent":
                guard inlineVal == nil else {
                    throw ScheduleCommandParseError.message(L("--no-silent does not take a value."))
                }
                guard !sawSilent else {
                    throw ScheduleCommandParseError.message(L("--silent and --no-silent cannot be combined."))
                }
                silent = false
                sawNoSilent = true
            case "--missed-alert":
                missedAlert = try parseBoolFlagValue(
                    try nextVal(flag: flagName, inline: inlineVal),
                    flag: "--missed-alert"
                )
            case "--tab-idle-close-hours":
                let rawHours = try nextVal(flag: flagName, inline: inlineVal).trimmingCharacters(in: .whitespacesAndNewlines)
                if rawHours.lowercased() == "default" {
                    tabIdleCloseHours = nil
                } else {
                    guard let hours = Double(rawHours), hours.isFinite, hours >= 0 else {
                        throw ScheduleCommandParseError.message(
                            L("--tab-idle-close-hours expects a non-negative number or 'default'.")
                        )
                    }
                    tabIdleCloseHours = hours
                }
            default:
                if tok.hasPrefix("--") {
                    throw ScheduleCommandParseError.message(L(format: "Unknown option: %@", flagName))
                }
                if cronExpr == nil && onceAt == nil && intervalMinutes == nil && !tok.hasPrefix("-") {
                    // Positional shorthand: first quoted arg can be a 5-field cron or ISO datetime.
                    if (try? FeishuCronExpression(tok)) != nil {
                        cronExpr = tok
                        triggerFlagCount += 1
                    } else if let parsed = FeishuScheduleTrigger.parseOnceDate(tok) {
                        onceAt = parsed
                        triggerFlagCount += 1
                    } else {
                        promptParts.append(tok)
                    }
                } else {
                    promptParts.append(tok)
                }
            }
            i += 1
        }

        if triggerFlagCount > 1 {
            throw ScheduleCommandParseError.message(L("Specify at most one of --cron, --at, or --every."))
        }

        let trigger: FeishuScheduleTrigger
        if let cronExpr {
            trigger = .cron(expression: cronExpr, timeZoneID: explicitTimeZone)
        } else if let onceAt {
            if explicitTimeZone != nil {
                throw ScheduleCommandParseError.message(L("--tz can only be set on cron schedules."))
            }
            trigger = .once(at: onceAt)
        } else if let intervalMinutes {
            if explicitTimeZone != nil {
                throw ScheduleCommandParseError.message(L("--tz can only be set on cron schedules."))
            }
            trigger = .interval(minutes: intervalMinutes)
        } else {
            throw ScheduleCommandParseError.showUsage
        }

        let explicitTarget: FeishuScheduleTarget?
        if let rawTarget {
            if targetChatID != nil {
                throw ScheduleCommandParseError.message(L("--target and --chat cannot be combined."))
            }
            guard let parsed = FeishuScheduleTarget.parse(rawTarget, allowInherit: true) else {
                throw ScheduleCommandParseError.message(
                    L(format: "Invalid target '%@'. Use dm, inherit, or a group chat ID (oc_…).", rawTarget)
                )
            }
            explicitTarget = parsed
        } else {
            explicitTarget = nil
        }

        if preconditionEnabled != nil && preconditionScript == nil {
            throw ScheduleCommandParseError.message(
                L("--precondition-enabled requires --precondition when creating a task.")
            )
        }
        let precondition = preconditionScript.map {
            FeishuSchedulePrecondition(script: $0, enabled: preconditionEnabled ?? true)
        }

        let prompt: String
        if let explicitPrompt {
            guard promptParts.isEmpty else {
                throw ScheduleCommandParseError.message(
                    L("Specify prompt once using either --prompt or positional text.")
                )
            }
            prompt = explicitPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            prompt = promptParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return ParsedScheduleAdd(
            name: name,
            trigger: trigger,
            calendarID: calendarID,
            calendarDayType: dayType,
            agent: agent,
            model: model,
            effort: effort,
            workingDirectory: cwd,
            prompt: prompt,
            targetChatID: targetChatID,
            target: explicitTarget,
            deliveryMode: deliveryMode,
            titleTemplate: titleTemplate,
            precondition: precondition,
            silent: silent,
            missedAlert: missedAlert,
            tabIdleCloseHours: tabIdleCloseHours
        )
    }

    nonisolated static func parseScheduleUpdateCommand(_ tokens: [String]) throws -> ParsedScheduleUpdate {
        guard !tokens.isEmpty else {
            throw ScheduleCommandParseError.showUsage
        }

        var patch = FeishuScheduledTaskPatch()
        var positional: [String] = []
        var triggerFlagCount = 0
        var sawMode = false
        var sawNotify = false
        var sawPrecondition = false
        var sawNoPrecondition = false
        var preconditionScript: String?
        var preconditionEnabled: Bool?
        var sawSilent = false
        var sawNoSilent = false

        var i = 0

        func nextVal(flag: String, inline: String?) throws -> String {
            if let inline { return inline }
            guard i + 1 < tokens.count else {
                throw ScheduleCommandParseError.message(L(format: "Option %@ is missing its value.", flag))
            }
            i += 1
            return tokens[i]
        }

        while i < tokens.count {
            let tok = tokens[i]
            if tok == "--" {
                positional.append(contentsOf: tokens[(i + 1)...])
                break
            }

            let (flagName, inlineVal) = splitLongFlag(tok)
            switch flagName {
            case "--prompt-file", "--precondition-file":
                throw ScheduleCommandParseError.message(
                    L(format: "%@ is not supported in Feishu chat; pass quoted text inline instead.", flagName)
                )
            case "--chat":
                throw ScheduleCommandParseError.message(L("Use --target instead of --chat for /schedule update."))
            case "--name":
                patch.name = try nextVal(flag: flagName, inline: inlineVal)
            case "--cron":
                let expr = try nextVal(flag: flagName, inline: inlineVal)
                patch.trigger = .cron(expression: expr, timeZoneID: nil)
                triggerFlagCount += 1
            case "--tz", "--time-zone":
                let rawTZ = try nextVal(flag: flagName, inline: inlineVal)
                guard let validTZ = FugueScheduleTimeZone.validatedIdentifier(rawTZ) else {
                    throw ScheduleCommandParseError.message(
                        L(format: "Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore).", rawTZ)
                    )
                }
                patch.timeZoneID = validTZ
            case "--at", "--once":
                let raw = try nextVal(flag: flagName, inline: inlineVal)
                guard let date = FeishuScheduleTrigger.parseOnceDate(raw) else {
                    throw ScheduleCommandParseError.message(
                        L(format: "Invalid date/time for %@: %@", flagName, raw)
                    )
                }
                patch.trigger = .once(at: date)
                triggerFlagCount += 1
            case "--every", "--interval":
                let raw = try nextVal(flag: flagName, inline: inlineVal)
                guard let mins = Int(raw), mins > 0 else {
                    throw ScheduleCommandParseError.message(L("--every expects a positive integer number of minutes."))
                }
                patch.trigger = .interval(minutes: mins)
                triggerFlagCount += 1
            case "--cal", "--calendar":
                patch.calendarID = try nextVal(flag: flagName, inline: inlineVal)
            case "--day", "--day-type":
                let raw = try nextVal(flag: flagName, inline: inlineVal)
                guard let parsed = FeishuCalendarDayType(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                    throw ScheduleCommandParseError.message(L("--day must be workday or restday."))
                }
                patch.calendarDayType = parsed
            case "--agent":
                let raw = try nextVal(flag: flagName, inline: inlineVal)
                guard let parsed = resolveLauncherAgent(raw) else {
                    throw ScheduleCommandParseError.message(L(format: "Unknown agent: %@", raw))
                }
                patch.agent = parsed
            case "--model":
                patch.model = try nextVal(flag: flagName, inline: inlineVal)
            case "--effort":
                patch.effort = try nextVal(flag: flagName, inline: inlineVal)
            case "--cwd":
                patch.workingDirectory = try nextVal(flag: flagName, inline: inlineVal)
            case "--prompt":
                patch.prompt = try nextVal(flag: flagName, inline: inlineVal)
            case "--mode":
                guard !sawNotify else {
                    throw ScheduleCommandParseError.message(L("--mode and --notify cannot be combined."))
                }
                patch.deliveryMode = try parseDeliveryModeFlagValue(try nextVal(flag: flagName, inline: inlineVal))
                sawMode = true
            case "--notify":
                guard inlineVal == nil else {
                    throw ScheduleCommandParseError.message(L("--notify does not take a value."))
                }
                guard !sawMode else {
                    throw ScheduleCommandParseError.message(L("--mode and --notify cannot be combined."))
                }
                patch.deliveryMode = .notifyOnly
                sawNotify = true
            case "--target":
                let rawTarget = try nextVal(flag: flagName, inline: inlineVal)
                guard let parsed = FeishuScheduleTarget.parse(rawTarget, allowInherit: true) else {
                    throw ScheduleCommandParseError.message(
                        L(format: "Invalid target '%@'. Use dm, inherit, or a group chat ID (oc_…).", rawTarget)
                    )
                }
                patch.target = parsed
            case "--title":
                patch.titleTemplate = try nextVal(flag: flagName, inline: inlineVal)
            case "--precondition":
                guard !sawNoPrecondition else {
                    throw ScheduleCommandParseError.message(
                        L("--no-precondition cannot be combined with other precondition options.")
                    )
                }
                preconditionScript = try nextVal(flag: flagName, inline: inlineVal)
                sawPrecondition = true
            case "--no-precondition":
                guard inlineVal == nil else {
                    throw ScheduleCommandParseError.message(L("--no-precondition does not take a value."))
                }
                guard !sawPrecondition && preconditionEnabled == nil else {
                    throw ScheduleCommandParseError.message(
                        L("--no-precondition cannot be combined with other precondition options.")
                    )
                }
                sawNoPrecondition = true
            case "--precondition-enabled":
                guard !sawNoPrecondition else {
                    throw ScheduleCommandParseError.message(
                        L("--no-precondition cannot be combined with other precondition options.")
                    )
                }
                preconditionEnabled = try parseBoolFlagValue(
                    try nextVal(flag: flagName, inline: inlineVal),
                    flag: "--precondition-enabled"
                )
            case "--silent":
                guard inlineVal == nil else {
                    throw ScheduleCommandParseError.message(L("--silent does not take a value."))
                }
                guard !sawNoSilent else {
                    throw ScheduleCommandParseError.message(L("--silent and --no-silent cannot be combined."))
                }
                patch.silent = true
                sawSilent = true
            case "--no-silent":
                guard inlineVal == nil else {
                    throw ScheduleCommandParseError.message(L("--no-silent does not take a value."))
                }
                guard !sawSilent else {
                    throw ScheduleCommandParseError.message(L("--silent and --no-silent cannot be combined."))
                }
                patch.silent = false
                sawNoSilent = true
            case "--missed-alert":
                patch.missedAlert = try parseBoolFlagValue(
                    try nextVal(flag: flagName, inline: inlineVal),
                    flag: "--missed-alert"
                )
            case "--tab-idle-close-hours":
                let rawHours = try nextVal(flag: flagName, inline: inlineVal).trimmingCharacters(in: .whitespacesAndNewlines)
                if rawHours.lowercased() == "default" {
                    patch.tabIdleCloseHours = .clear
                } else {
                    guard let hours = Double(rawHours), hours.isFinite, hours >= 0 else {
                        throw ScheduleCommandParseError.message(
                            L("--tab-idle-close-hours expects a non-negative number or 'default'.")
                        )
                    }
                    patch.tabIdleCloseHours = .set(hours)
                }
            default:
                if tok.hasPrefix("-") {
                    throw ScheduleCommandParseError.message(L(format: "Unknown option: %@", flagName))
                }
                positional.append(tok)
            }
            i += 1
        }

        if triggerFlagCount > 1 {
            throw ScheduleCommandParseError.message(L("Specify at most one of --cron, --at, or --every."))
        }
        if patch.timeZoneID != nil, let trigger = patch.trigger {
            if case .cron = trigger {
                // Allowed
            } else {
                throw ScheduleCommandParseError.message(L("--tz can only be set on cron schedules."))
            }
        }

        if sawNoPrecondition {
            patch.precondition = .clear
        } else if let script = preconditionScript {
            patch.precondition = .set(script: script, enabled: preconditionEnabled)
        } else if let enabled = preconditionEnabled {
            patch.precondition = .setEnabled(enabled)
        }

        guard let idOrName = positional.first, !idOrName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ScheduleCommandParseError.showUsage
        }
        guard positional.count == 1 else {
            throw ScheduleCommandParseError.message(L("Unexpected extra arguments for /schedule update."))
        }
        guard !patch.isEmpty else {
            throw ScheduleCommandParseError.message(L("Specify at least one field to update."))
        }

        return ParsedScheduleUpdate(idOrName: idOrName, patch: patch)
    }

    // MARK: - Cards & Pure Card Formatters

    nonisolated static func formatScheduleListMarkdown(
        tasks: [FeishuScheduledTask],
        preferences: FeishuBridgePreferences,
        discoveredChats: [FeishuDiscoveredChat] = [],
        systemTimeZone: TimeZone = .current,
        calendarStatusProvider: (FeishuScheduledTask) -> FeishuScheduleTaskCalendarStatus?
    ) -> String {
        if tasks.isEmpty {
            return "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L("No scheduled tasks yet. Use `/schedule add --cron \"0 9 * * 1-5\" --cal cn <prompt>` or configure tasks in Fugue Settings.")))</font>"
        }
        return tasks.prefix(20).map { task -> String in
            let calStatus = calendarStatusProvider(task)
            let calExpired = calStatus?.isExpired == true
            let icon: String
            switch task.state {
            case .active: icon = calExpired ? "⚠️" : "🟢"
            case .paused: icon = "⏸"
            case .completed: icon = "✅"
            }
            let silentTag = task.silent ? " · 🔇 \(L("Silent"))" : ""
            let tzID = task.runtimeTimeZoneIdentifier(
                defaultTimeZoneID: preferences.scheduleDefaultTimeZone,
                systemTimeZone: systemTimeZone
            )
            let tzBadge = " · 🌐 `\(tzID)`"
            let calBadge = task.calendarID.map {
                calExpired
                    ? " · 📅 \($0)/\(task.calendarDayType.label) ⚠️ \(L("Calendar expired"))"
                    : " · 📅 \($0)/\(task.calendarDayType.label)"
            } ?? ""
            let targetLabel = FeishuScheduleDisplayHelpers.targetDisplayText(
                target: task.target,
                defaultTarget: preferences.scheduleDefaultTarget,
                discoveredChats: discoveredChats
            )
            let targetBadge = " · 🎯 \(FeishuStreamingCardBuilder.escapeMarkdownInline(targetLabel))"
            let nextText = task.nextRunAt.map { " · \(L("Next")): `\(FeishuScheduleTrigger.formatLocalTimestamp($0))`" } ?? ""
            let ledgerText = FeishuScheduleDisplayHelpers.ledgerSummaryText(task.stats)
            let streakSuffix: String
            if let streak = FeishuScheduleDisplayHelpers.consecutiveFailuresText(task.stats.consecutiveFailures) {
                streakSuffix = " · <font color='red'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(streak))</font>"
            } else {
                streakSuffix = ""
            }
            return "\(icon) **\(FeishuStreamingCardBuilder.escapeMarkdownInline(task.name))** (`\(task.shortID)`)\(silentTag)\n   `\(task.trigger.displaySummary)`\(tzBadge)\(calBadge)\(targetBadge)\(nextText)\n   <font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(ledgerText))</font>\(streakSuffix)"
        }.joined(separator: "\n")
    }

    private func postScheduleListCard(
        engine: FeishuScheduleEngine,
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?
    ) async {
        let tasks = engine.tasks
        let body = Self.formatScheduleListMarkdown(
            tasks: tasks,
            preferences: env.preferences(),
            discoveredChats: env.discoveredChats(),
            systemTimeZone: engine.systemTimeZoneProvider(),
            calendarStatusProvider: { engine.calendarStatus(for: $0) }
        )
        await postStatusReply(
            title: "⏰ \(L("Scheduled Tasks"))",
            tagText: "\(tasks.filter(\.isEnabled).count)/\(tasks.count)",
            tagColor: "blue",
            bodyMarkdown: body,
            msg: msg,
            binding: binding
        )
    }

    nonisolated static func formatScheduleShowMarkdown(
        task: FeishuScheduledTask,
        preferences: FeishuBridgePreferences,
        discoveredChats: [FeishuDiscoveredChat] = [],
        nextRunAt: Date?,
        nextTitlePreview: String?,
        calendarStatus: FeishuScheduleTaskCalendarStatus?,
        calendarCheck: FeishuCalendarCheck?,
        systemTimeZone: TimeZone = .current
    ) -> String {
        let status = FeishuScheduleDisplayHelpers.taskStatusPresentation(task: task, calendarStatus: calendarStatus)
        var statusLine = status.label
        if status.calendarExpired {
            if let covEnd = calendarStatus?.coverageEnd, !covEnd.isEmpty {
                statusLine = "\(status.label) (\(L(format: "ended %@", covEnd)))"
            }
        }

        let targetDisplay: String
        switch task.target {
        case .inherit:
            targetDisplay = FeishuScheduleDisplayHelpers.targetDisplayText(
                target: .inherit,
                defaultTarget: preferences.scheduleDefaultTarget,
                discoveredChats: discoveredChats,
                includeResolvedForInherit: true
            )
        case .direct:
            targetDisplay = L("Direct Message")
        case .group(let chatID):
            targetDisplay = FeishuScheduleDisplayHelpers.groupDisplayName(
                chatID: chatID,
                discoveredChats: discoveredChats,
                includeFullIDWithName: true
            )
        }

        let tzID = task.runtimeTimeZoneIdentifier(
            defaultTimeZoneID: preferences.scheduleDefaultTimeZone,
            systemTimeZone: systemTimeZone
        )
        let tzSuffix: String
        switch task.resolvedTimeZoneSource(defaultTimeZoneID: preferences.scheduleDefaultTimeZone) {
        case "default": tzSuffix = " (\(L("Default")))"
        case "system": tzSuffix = " (\(L("System")))"
        default: tzSuffix = ""
        }

        var lines: [String] = [
            "**\(FeishuStreamingCardBuilder.escapeMarkdownInline(task.name))** (`\(task.id)`)",
            "• \(L("Status")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(statusLine))",
            "• \(L("Schedule")): `\(task.trigger.displaySummary)` (`\(task.trigger.kindLabel)`)",
            "• \(L("Time Zone")): `\(tzID)`\(tzSuffix)"
        ]

        if let calID = task.calendarID {
            var calDesc = "`\(calID)` (\(task.calendarDayType.label))"
            if let summary = calendarCheck?.localizedSummary, !summary.isEmpty {
                calDesc += " — \(FeishuStreamingCardBuilder.escapeMarkdownInline(summary))"
            }
            lines.append("• \(L("Work Calendar")): \(calDesc)")
        } else {
            lines.append("• \(L("Work Calendar")): \(L("None"))")
        }

        lines.append("• \(L("Mode")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(task.deliveryMode.label))")
        lines.append("• \(L("Agent")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(task.agent.displayName))")
        lines.append("• \(L("Model")): \(task.model.map { "`\($0)`" } ?? L("Default"))")
        lines.append("• \(L("Effort")): \(task.effort.map { "`\($0)`" } ?? L("Default"))")
        lines.append("• \(L("Working Directory")): `\(task.workingDirectory)`")
        lines.append("• \(L("Target")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(targetDisplay))")

        if let customTemplate = task.titleTemplate, !customTemplate.isEmpty {
            lines.append("• \(L("Title Template")): `\(customTemplate)`")
        } else {
            lines.append("• \(L("Title Template")): `\(preferences.scheduleDefaultTitleTemplate)` (\(L("Default")))")
        }

        let nextRunText = nextRunAt.map(FeishuScheduleTrigger.formatLocalTimestamp) ?? L("None")
        lines.append("• \(L("Next run")): `\(nextRunText)`")
        if let nextTitlePreview, !nextTitlePreview.isEmpty {
            lines.append("• \(L("Next title preview")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(nextTitlePreview))")
        }

        lines.append("• \(L("Silent")): \(task.silent ? L("Enabled") : L("Disabled"))")
        lines.append("• \(L("Missed Alert")): \(task.missedAlert ? L("Enabled") : L("Disabled"))")

        if let idleHours = task.tabIdleCloseHours {
            let idleText = idleHours == 0
                ? L("Disabled (0h)")
                : "\(FeishuScheduleDisplayHelpers.formatHours(idleHours))h"
            lines.append("• \(L("Idle Tab Close (h)")): \(idleText)")
        } else {
            let eff = preferences.scheduleTabIdleCloseHours
            let effText = eff == 0
                ? L("Disabled (0h)")
                : "\(FeishuScheduleDisplayHelpers.formatHours(eff))h"
            lines.append("• \(L("Idle Tab Close (h)")): \(effText) (\(L("Default")))")
        }

        if let lastAt = task.lastRunAt {
            let outcomeText = task.lastRunOutcome?.localizedLabel ?? "-"
            let summarySuffix = (task.lastRunSummary?.isEmpty == false)
                ? " — \(FeishuStreamingCardBuilder.escapeMarkdownInline(task.lastRunSummary!))"
                : ""
            lines.append("• \(L("Last Run")): `\(FeishuScheduleTrigger.formatLocalTimestamp(lastAt))` (\(FeishuStreamingCardBuilder.escapeMarkdownInline(outcomeText)))\(summarySuffix)")
        } else {
            lines.append("• \(L("Last Run")): \(L("Never"))")
        }

        let ledgerText = FeishuScheduleDisplayHelpers.ledgerSummaryText(task.stats)
        if let streakText = FeishuScheduleDisplayHelpers.consecutiveFailuresText(task.stats.consecutiveFailures) {
            lines.append("• \(L("Stats")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(ledgerText)) · <font color='red'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(streakText))</font>")
        } else {
            lines.append("• \(L("Stats")): \(FeishuStreamingCardBuilder.escapeMarkdownInline(ledgerText))")
        }

        if let lastMissed = task.stats.lastMissedAt {
            lines.append("• \(L("Last Missed")): `\(FeishuScheduleTrigger.formatLocalTimestamp(lastMissed))`")
        }
        if let alertSent = task.stats.failureAlertSentAt {
            lines.append("• \(L("Failure Alert Sent")): `\(FeishuScheduleTrigger.formatLocalTimestamp(alertSent))`")
        }

        lines.append("• \(L("Created")): `\(FeishuScheduleTrigger.formatLocalTimestamp(task.createdAt))` · \(L("Updated")): `\(FeishuScheduleTrigger.formatLocalTimestamp(task.updatedAt))`")

        if let pre = task.precondition {
            let preState = pre.enabled ? L("Enabled") : L("Disabled")
            let truncatedPre = FeishuScheduleDisplayHelpers.truncatedPromptForCard(pre.script)
            let preFence = FeishuScheduleDisplayHelpers.markdownCodeFence(for: truncatedPre.text)
            lines.append("• \(L("Precondition")): \(preState)")
            lines.append("\(preFence)bash\n\(truncatedPre.text)\n\(preFence)")
            if truncatedPre.isTruncated {
                lines.append("<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L(format: "Truncated: showing first %@ of %@ characters.", String(FeishuScheduleDisplayHelpers.maxCardPromptCharacters), String(truncatedPre.totalCount))))</font>")
            }
        } else {
            lines.append("• \(L("Precondition")): \(L("None"))")
        }

        let truncatedPrompt = FeishuScheduleDisplayHelpers.truncatedPromptForCard(task.prompt)
        let promptFence = FeishuScheduleDisplayHelpers.markdownCodeFence(for: truncatedPrompt.text)
        lines.append("• \(L("Prompt")):")
        lines.append("\(promptFence)\n\(truncatedPrompt.text)\n\(promptFence)")
        if truncatedPrompt.isTruncated {
            lines.append("<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L(format: "Truncated: showing first %@ of %@ characters.", String(FeishuScheduleDisplayHelpers.maxCardPromptCharacters), String(truncatedPrompt.totalCount))))</font>")
        }

        return lines.joined(separator: "\n")
    }

    private func postScheduleShowCard(
        query: String,
        engine: FeishuScheduleEngine,
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?
    ) async {
        guard let task = engine.findTask(matching: query) else {
            await postScheduleNotFound(query: query, msg: msg, binding: binding)
            return
        }
        let prefs = env.preferences()
        let systemTZ = engine.systemTimeZoneProvider()
        let nextPreview = engine.preview(for: task)
        let nextRunAt = task.state == .active ? (task.nextRunAt ?? nextPreview.nextRunAt) : nil
        let previewDate = nextRunAt ?? nextPreview.nextRunAt ?? engine.now()
        let nextTitlePreview = FeishuScheduleTitleTemplate.preview(
            for: task,
            nextRunAt: previewDate,
            defaultTemplate: prefs.scheduleDefaultTitleTemplate,
            defaultTimeZoneID: prefs.scheduleDefaultTimeZone,
            systemTimeZone: systemTZ,
            nextRunNumber: engine.nextDispatchedRunNumber(for: task.id)
        )
        let calStatus = engine.calendarStatus(for: task)
        let status = FeishuScheduleDisplayHelpers.taskStatusPresentation(task: task, calendarStatus: calStatus)
        let tagColor: String
        switch status.tone {
        case .active: tagColor = "green"
        case .paused: tagColor = "neutral"
        case .completed: tagColor = "blue"
        case .expired: tagColor = "red"
        }

        let body = Self.formatScheduleShowMarkdown(
            task: task,
            preferences: prefs,
            discoveredChats: env.discoveredChats(),
            nextRunAt: nextRunAt,
            nextTitlePreview: nextTitlePreview,
            calendarStatus: calStatus,
            calendarCheck: nextPreview.calendarCheck,
            systemTimeZone: systemTZ
        )
        await postStatusReply(
            title: "📋 \(L("Scheduled Task Details"))",
            tagText: status.label,
            tagColor: tagColor,
            bodyMarkdown: body,
            msg: msg,
            binding: binding
        )
    }

    private func postCalendarsCard(
        engine: FeishuScheduleEngine,
        checkDate: Date,
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?
    ) async {
        let calendars = FeishuWorkCalendarRegistry.listCalendars(
            localFileURL: engine.calendarFileURL,
            autoFileURL: engine.autoCalendarFileURL
        )
        var lines = calendars.map { cal -> String in
            let sourceText = cal.kind.localizedLabel
            if let err = cal.error {
                return "• `\(cal.id)` (\(sourceText)) — ⚠️ \(err)"
            }
            let check = FeishuWorkCalendarRegistry.checkForTask(
                calendarID: cal.id,
                dayType: .workday,
                isOnceTrigger: false,
                at: checkDate,
                localFileURL: engine.calendarFileURL,
                autoFileURL: engine.autoCalendarFileURL
            )
            let statusBadge = check?.localizedSummary ?? ""
            let cov = cal.coverage.map { "\($0.start)..\($0.end)" } ?? ""
            return "• **\(FeishuStreamingCardBuilder.escapeMarkdownInline(cal.displayLabel))** · `\(sourceText)` · `\(cov)`\n   \(FeishuStreamingCardBuilder.escapeMarkdownInline(statusBadge))"
        }
        let autoStatus = engine.workCalendarAutoUpdateStatus()
        let autoStateText = autoStatus.enabled ? L("Enabled") : L("Disabled")
        let lastCheckedText = autoStatus.lastCheckedAt.map(FeishuScheduleTrigger.formatLocalTimestamp) ?? L("Never")
        let covEndText = autoStatus.currentCoverageEnd ?? "-"
        lines.append("")
        lines.append("<font color='grey'>\(L(format: "Auto-update: %@ · Coverage through: %@ · Last check: %@ (%@)", autoStateText, covEndText, lastCheckedText, autoStatus.outcome.localizedLabel))</font>")
        await postStatusReply(
            title: "📅 \(L("Work Calendars"))",
            tagText: "\(calendars.count)",
            tagColor: "blue",
            bodyMarkdown: lines.joined(separator: "\n"),
            msg: msg,
            binding: binding
        )
    }

    nonisolated static func formatScheduleRunsMarkdown(runs: [FeishuScheduleRunRecord]) -> String {
        if runs.isEmpty {
            return "<font color='grey'>\(FeishuStreamingCardBuilder.escapeMarkdownInline(L("No scheduled task runs recorded yet.")))</font>"
        }
        return runs.map { run -> String in
            let icon: String
            switch run.outcome {
            case .completed:
                icon = "✅"
            case .dispatched:
                icon = "⏳"
            case .skippedCalendar, .skippedPrecondition, .skippedOverlap:
                icon = "⏭"
            case .missed:
                icon = "⚠️"
            case .failed, .timedOut, .interrupted:
                icon = "❌"
            }
            let ts = FeishuScheduleTrigger.formatLocalTimestamp(run.startedAt)
            let runNum = run.runNumber.map { " #\($0)" } ?? ""
            let outcomeLabel = FeishuStreamingCardBuilder.escapeMarkdownInline(run.outcome.localizedLabel)
            let triggerLabel = FeishuStreamingCardBuilder.escapeMarkdownInline(run.triggerKind.localizedLabel)
            let detail = run.detail.isEmpty ? "" : " — \(FeishuStreamingCardBuilder.escapeMarkdownInline(run.detail))"
            return "\(icon) `\(ts)` **\(FeishuStreamingCardBuilder.escapeMarkdownInline(run.taskName))**\(runNum) (\(outcomeLabel) · \(triggerLabel))\(detail)"
        }.joined(separator: "\n")
    }

    private func postScheduleRunsCard(
        engine: FeishuScheduleEngine,
        taskFilter: String?,
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?
    ) async {
        let runs = engine.recentRuns(taskID: taskFilter, limit: 10)
        let body = Self.formatScheduleRunsMarkdown(runs: runs)
        await postStatusReply(
            title: "📜 \(L("Schedule Run History"))",
            tagText: "\(runs.count)",
            tagColor: "blue",
            bodyMarkdown: body,
            msg: msg,
            binding: binding
        )
    }

    nonisolated static var scheduleUsageMarkdown: String {
        [
            L("• `/schedule [list]` — list all scheduled tasks"),
            L("• `/schedule show <id|name>` — inspect all fields, stats, and next title preview"),
            L("• `/schedule add --cron \"0 9 * * 1-5\" [--tz IANA] [--cal cn] [--day workday|restday] [--agent claude] [--model ...] [--effort ...] [--cwd ~] [--name ...] [--target dm|inherit|oc_...] [--title \"...\"] [--precondition \"...\"] [--silent] [--missed-alert true|false] [--tab-idle-close-hours N] [--notify] <prompt>`"),
            L("• `/schedule update <id|name> [--name ...] [--cron|--at|--every ...] [--tz IANA] [--cal id|none] [--day ...] [--agent ...] [--model ...] [--effort ...] [--cwd ...] [--prompt \"...\"] [--mode launch|notify|--notify] [--target dm|inherit|oc_...] [--title \"...\"] [--precondition \"...\"|--no-precondition|--precondition-enabled true|false] [--silent|--no-silent] [--missed-alert true|false] [--tab-idle-close-hours N|default]`"),
            L("• `/schedule run <id|name> [--skip-precondition]` — trigger a task immediately"),
            L("• `/schedule pause|resume|delete <id|name>` — pause, resume, or remove a task"),
            L("• `/schedule runs [id|name]` — show recent run history"),
            L("• `/schedule calendars [YYYY-MM-DD] [--refresh]` — inspect or refresh work calendars")
        ].joined(separator: "\n")
    }

    private func postScheduleUsageCard(
        msg: FeishuInboundMessage,
        binding: FeishuTopicBinding?
    ) async {
        await postStatusReply(
            title: "⏰ \(L("Scheduled Tasks"))",
            tagText: L("Usage"),
            tagColor: "blue",
            bodyMarkdown: Self.scheduleUsageMarkdown,
            msg: msg,
            binding: binding
        )
    }

    nonisolated static func resolveLauncherAgent(_ raw: String) -> FeishuLauncherAgent? {
        switch raw.lowercased() {
        case "claude", "claude-code", "cc": return .claude
        case "codex": return .codex
        case "traex", "trae": return .traex
        case "agy", "antigravity": return .antigravity
        case "cursor", "cursor-agent": return .cursor
        default: return FeishuLauncherAgent(rawValue: raw.lowercased())
        }
    }

    /// Shell-style tokenizer that preserves newlines inside single/double quotes and keeps empty quoted tokens (`""` / `''`).
    nonisolated static func tokenizeShellStyle(_ raw: String) -> [String] {
        // Normalize CRLF / CR to LF so quoted multiline prompts always use clean `\n`.
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var tokens: [String] = []
        var current = ""
        var hasToken = false
        var quote: Character?
        var escaping = false

        for ch in normalized {
            if escaping {
                if quote == "\"" {
                    // POSIX double-quote escape rules: only `"`, `\`, `$`, `` ` `` unescape; keep literal `\` otherwise.
                    if ch == "\"" || ch == "\\" || ch == "$" || ch == "`" {
                        current.append(ch)
                    } else {
                        current.append("\\")
                        current.append(ch)
                    }
                } else {
                    current.append(ch)
                }
                hasToken = true
                escaping = false
                continue
            }
            if ch == "\\" && quote != "'" {
                escaping = true
                hasToken = true
                continue
            }
            if let q = quote {
                if ch == q {
                    quote = nil
                } else {
                    current.append(ch)
                }
                hasToken = true
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                hasToken = true
                continue
            }
            if ch.isWhitespace {
                if hasToken {
                    tokens.append(current)
                    current = ""
                    hasToken = false
                }
            } else {
                current.append(ch)
                hasToken = true
            }
        }
        if escaping {
            current.append("\\")
            hasToken = true
        }
        if hasToken {
            tokens.append(current)
        }
        return tokens
    }
}
