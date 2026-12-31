import Foundation

/// Shared JSON, table, and human-readable output formatters used by both `FugueCLI` and `Fugue`.
public enum ControlCLIFormatter: Sendable {
    public static func jsonLine(_ value: Any, pretty: Bool) -> Data? {
        let options: JSONSerialization.WritingOptions = pretty
            ? [.prettyPrinted, .sortedKeys, .fragmentsAllowed]
            : [.sortedKeys, .fragmentsAllowed]
        guard var data = try? JSONSerialization.data(withJSONObject: value, options: options) else {
            return nil
        }
        data.append(10)
        return data
    }

    public static func writeJSON(_ value: Any, pretty: Bool) {
        if let data = jsonLine(value, pretty: pretty) {
            FileHandle.standardOutput.write(data)
        }
    }

    public static func formatVersion(
        _ value: [String: Any],
        fallbackVersion: String,
        fallbackBuild: String
    ) -> String {
        let v = value["version"] as? String ?? fallbackVersion
        let b = value["build"] as? String ?? fallbackBuild
        return "Fugue \(v) (\(b))"
    }

    public static func formatCapture(text: String, trim: Bool) -> String {
        guard trim else { return text }
        var lines = text.components(separatedBy: "\n")
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeLast()
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func formatActions(_ actions: [[String: Any]]) -> [String] {
        actions.map { row in
            let name = row["name"] as? String ?? ""
            let origin = row["origin"] as? String ?? ""
            let title = row["title"] as? String ?? ""
            let shortcut = row["shortcut"] as? String ?? ""
            return [name, "[\(origin)]", title, shortcut.isEmpty ? nil : shortcut]
                .compactMap { $0 }
                .joined(separator: "  ")
        }
    }

    public static func formatListing(_ records: [[String: Any]]) -> [String] {
        records.map { record in
            [
                record["session_id"] as? String,
                record["window_id"] as? String,
                record["block_id"] as? String,
                record["label"] as? String,
                record["title"] as? String,
            ]
            .compactMap { $0 }
            .joined(separator: "  ")
        }
    }

    public static func formatAPIList(quiet: Bool) -> [String] {
        var lines: [String] = []
        for method in LocalControlAPICatalog.methods {
            lines.append(quiet ? method.name : method.name.padding(toLength: 32, withPad: " ", startingAt: 0) + method.summary)
        }
        if !quiet { lines.append("") }
        for method in LocalControlAPICatalog.blockMethods {
            let name = LocalControlAPICatalog.terminalCreator + "." + method.name
            lines.append(quiet ? name : name.padding(toLength: 44, withPad: " ", startingAt: 0) + method.summary)
        }
        return lines
    }

    public static func formatAPIDescribe(_ method: LocalControlAPICatalog.Method) -> String {
        var lines = [method.name + "\n\n" + method.summary]
        if !method.args.isEmpty {
            lines.append("\nArguments:")
            for (arg, text) in method.args {
                lines.append("  " + arg.padding(toLength: 18, withPad: " ", startingAt: 0) + text)
            }
        }
        return lines.joined(separator: "\n")
    }

    public static func formatKeymap(_ value: [String: Any]) -> [String] {
        var lines: [String] = []
        for binding in value["bindings"] as? [[String: Any]] ?? [] {
            let keys = (binding["keys"] as? [String] ?? []).joined(separator: " ")
            lines.append([
                keys.padding(toLength: max(keys.count, 18), withPad: " ", startingAt: 0),
                binding["action"] as? String ?? "",
                binding["title"] as? String ?? "",
            ].joined(separator: "  "))
        }
        lines.append(contentsOf: formatDiagnostics(value["diagnostics"] as? [[String: Any]] ?? []))
        return lines
    }

    public static func formatConfigReload(_ value: [String: Any]) -> [String] {
        var lines = ["Reloaded " + (value["path"] as? String ?? "") + " (generation \(value["generation"] ?? 0))"]
        if let error = value["error"] as? String {
            lines.append("error: " + error)
        }
        lines.append(contentsOf: formatDiagnostics(value["diagnostics"] as? [[String: Any]] ?? []))
        return lines
    }

    public static func formatDiagnostics(_ diagnostics: [[String: Any]]) -> [String] {
        diagnostics.map { diagnostic in
            (diagnostic["severity"] as? String ?? "") + ": "
                + (diagnostic["source"] as? String ?? "") + ": "
                + (diagnostic["message"] as? String ?? "")
        }
    }

    public static func formatEvent(_ event: [String: Any]) -> String {
        func short(_ id: Any?) -> String {
            (id as? String).map { "…" + String($0.suffix(6)) } ?? ""
        }
        func compact(_ value: Any?) -> String {
            guard let value,
                  let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]) else {
                return "{}"
            }
            return String(decoding: data, as: UTF8.self)
        }
        let type = event["type"] as? String ?? "?"
        let payload = event["payload"] as? [String: Any] ?? [:]
        guard type == "session_event", let inner = payload["event"] as? [String: Any] else {
            let id = payload["session_id"] ?? (payload["session"] as? [String: Any])?["session_id"]
            return type.padding(toLength: 22, withPad: " ", startingAt: 0) + "  " + short(id) + "  " + compact(payload)
        }
        let innerType = inner["type"] as? String ?? "?"
        let innerPayload = inner["payload"] as? [String: Any] ?? [:]
        if innerType == "block_event" {
            return "block_event".padding(toLength: 22, withPad: " ", startingAt: 0) + "  " + short(innerPayload["block_id"]) + "  "
                + (innerPayload["creator_name"] as? String ?? "") + "." + (innerPayload["name"] as? String ?? "") + " " + compact(innerPayload["payload"])
        }
        let subject = innerPayload["block_id"] ?? innerPayload["window_id"] ?? payload["session_id"]
        var details = innerPayload
        details.removeValue(forKey: "block_id")
        details.removeValue(forKey: "window_id")
        let text: String
        if details.count == 1, let revision = details["revision"] {
            text = "revision \(revision)"
        } else if details.isEmpty {
            text = "session " + short(payload["session_id"])
        } else {
            text = compact(details)
        }
        return innerType.padding(toLength: 22, withPad: " ", startingAt: 0) + "  " + short(subject) + "  " + text
    }

    public static func formatWeb(_ value: [String: Any], subcommand: String) -> String {
        switch subcommand.lowercased() {
        case "qr":
            let qr = value["qr"] as? String ?? ""
            let url = value["url"] as? String ?? ""
            if !qr.isEmpty, !url.isEmpty {
                return qr + "\n\n" + url
            }
            return url
        case "status", "on", "off":
            let enabled = (value["enabled"] as? Bool) ?? false
            var lines: [String] = ["Web Shell: " + (enabled ? "enabled" : "disabled")]
            if let url = value["url"] as? String, !url.isEmpty {
                lines.append("URL: " + url)
            }
            if let relay = value["relay_state"] as? String, !relay.isEmpty {
                lines.append("Relay: " + relay)
            }
            if let count = value["active_sessions"] as? Int {
                lines.append("Active sessions: \(count)")
            }
            return lines.joined(separator: "\n")
        default:
            return value["url"] as? String ?? ""
        }
    }

    public static func formatFeishuAuth(_ value: [String: Any], authAction: String) -> String {
        switch authAction.lowercased() {
        case "token":
            return value["access_token"] as? String ?? ""
        case "status":
            let authorized = (value["authorized"] as? Bool) ?? false
            var lines: [String] = ["Feishu User OAuth: " + (authorized ? "authorized" : "not authorized")]
            if let account = value["account"] as? [String: Any] {
                let name = (account["user_name"] as? String) ?? ""
                let openID = (account["open_id"] as? String) ?? ""
                let who = name.isEmpty ? openID : "\(name) (\(openID))"
                if !who.isEmpty { lines.append("Account: \(who)") }
                if let count = account["granted_scopes_count"] as? Int {
                    lines.append("Scopes: \(count)")
                }
                if let exp = account["expires_at"] as? String, !exp.isEmpty {
                    lines.append("Access expires: \(exp)")
                }
                if let rexp = account["refresh_expires_at"] as? String, !rexp.isEmpty {
                    lines.append("Refresh expires: \(rexp)")
                }
            }
            if let uri = value["redirect_uri"] as? String, !uri.isEmpty {
                lines.append("Redirect URI: \(uri)")
            }
            if let keepalive = value["keepalive_enabled"] as? Bool {
                lines.append("Keepalive: " + (keepalive ? "enabled" : "disabled"))
            }
            return lines.joined(separator: "\n")
        case "login", "request":
            let status = (value["status"] as? String) ?? ""
            if status == "reused" || status == "refreshed" {
                let account = value["account"] as? [String: Any]
                let who = (account?["user_name"] as? String) ?? (account?["open_id"] as? String) ?? "user"
                return "Feishu User OAuth \(status) for \(who) (no re-authorization needed)."
            }
            var lines: [String] = ["Open this URL to authorize Feishu User OAuth:"]
            if let authURL = value["auth_url"] as? String, !authURL.isEmpty {
                lines.append(authURL)
            }
            if let uri = value["redirect_uri"] as? String, !uri.isEmpty {
                lines.append("Redirect URI: \(uri)")
            }
            return lines.joined(separator: "\n")
        case "refresh":
            let account = value["account"] as? [String: Any]
            let exp = (account?["expires_at"] as? String) ?? ""
            return exp.isEmpty ? "Refreshed Feishu User OAuth token." : "Refreshed Feishu User OAuth token (expires \(exp))."
        case "revoke":
            let revoked = (value["revoked"] as? Bool) ?? false
            return revoked ? "Revoked stored Feishu User OAuth token." : "No stored Feishu User OAuth token found."
        case "callback":
            return (value["message"] as? String) ?? "Authorization completed."
        default:
            return ""
        }
    }

    /// One-line summary of `fugue feishu route`: where the terminal's topics open and whether its
    /// live topic is there yet.
    public static func formatFeishuRoute(_ value: [String: Any]) -> String {
        let state = (value["state"] as? String) ?? "unrouted"
        let chatID = (value["chat_id"] as? String) ?? ""
        let chatName = (value["chat_name"] as? String) ?? ""
        let group = chatName.isEmpty || chatName == chatID ? chatID : "\(chatName) (\(chatID))"
        var lines: [String] = []
        switch state {
        case "bound":
            let root = (value["root_message_id"] as? String) ?? ""
            lines.append("Routed to \(group); live topic \(root)")
        case "pending":
            lines.append("Routed to \(group); the topic opens when an agent runs in this terminal")
        default:
            if (value["cleared"] as? Bool) == true, let previous = value["previous_chat_id"] as? String {
                lines.append("No longer routed to \(previous); new topics follow the default target")
            } else {
                lines.append("Not routed; new topics follow the default target")
            }
        }
        if let previousRoot = value["previous_root_message_id"] as? String, !previousRoot.isEmpty {
            let previousChat = (value["previous_chat_id"] as? String).map { " in \($0)" } ?? ""
            lines.append("Previous topic \(previousRoot)\(previousChat) stays, with a note")
        }
        if let warning = value["warning"] as? String, !warning.isEmpty {
            lines.append("Warning: \(warning)")
        }
        return lines.joined(separator: "\n")
    }

    public static func formatFeishu(_ value: [String: Any], subcommand: String) -> String {
        if subcommand == "user_send" {
            if let rows = value["targets"] as? [[String: Any]] {
                return rows.map { row in
                    ["kind", "id", "display_name"].map { row[$0] as? String ?? "" }.joined(separator: "\t")
                }.joined(separator: "\n")
            }
            if value["status"] as? String == "unknown", value["retryable"] as? Bool == false {
                return "Check the destination. This provider cannot safely retry. " + (value["ticket_id"] as? String ?? "")
            }
            if value["status"] as? String == "qr_required" {
                return value["dm_card_sent"] as? Bool == true ? "Scan the QR code in your bot DM."
                    : "Run in a terminal or use --dm to scan the sign-in QR code."
            }
            if let url = value["auth_url"] as? String { return "Authorize personal sending in your browser:\n" + url }
            if let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) {
                return String(decoding: data, as: UTF8.self)
            }
        }
        switch subcommand.lowercased() {
        case "status":
            let enabled = (value["enabled"] as? Bool) ?? false
            let conn = (value["connection_state"] as? String) ?? "disconnected"
            var lines: [String] = ["Feishu: " + (enabled ? conn : "disabled")]
            if let bot = value["bot_name"] as? String, !bot.isEmpty {
                lines.append("Bot: " + bot)
            }
            if let target = value["target_id"] as? String, !target.isEmpty {
                let kind = (value["target_type"] as? String) ?? ""
                lines.append("Target: \(target)" + (kind.isEmpty ? "" : " (\(kind))"))
            }
            if let count = value["bound_topics_count"] as? Int {
                lines.append("Bound topics: \(count)")
            }
            if let topic = value["current_pane_topic"] as? [String: Any],
               let rootID = topic["root_message_id"] as? String, !rootID.isEmpty {
                let layout = (topic["layout"] as? String) ?? "topic"
                let chat = (topic["chat_id"] as? String) ?? ""
                let suffix = chat.isEmpty ? "" : " in \(chat)"
                lines.append("Current pane: \(layout) \(rootID)\(suffix)")
            }
            return lines.joined(separator: "\n")
        case "chats":
            let chats = value["chats"] as? [[String: Any]] ?? []
            if chats.isEmpty { return "No Feishu group chats discovered." }
            return chats.map { row in
                let id = (row["chat_id"] as? String) ?? ""
                let name = (row["name"] as? String) ?? ""
                return name.isEmpty ? id : "\(id)  \(name)"
            }.joined(separator: "\n")
        case "send":
            let ids = value["message_ids"] as? [String] ?? []
            let delivery = (value["delivery"] as? String) ?? "sent"
            let target = (value["receive_id"] as? String) ?? (value["reply_to"] as? String) ?? ""
            let suffix = target.isEmpty ? "" : " -> \(target)"
            if ids.count <= 1 {
                let id = ids.first ?? (value["message_id"] as? String) ?? ""
                return "Sent (\(delivery)\(suffix))" + (id.isEmpty ? "" : ": \(id)")
            }
            return "Sent \(ids.count) messages (\(delivery)\(suffix)): " + ids.joined(separator: ", ")
        case "title":
            let title = (value["title"] as? String) ?? ""
            let rootID = (value["root_message_id"] as? String) ?? ""
            if !rootID.isEmpty {
                return "Updated topic title (\(rootID)): \(title)"
            }
            return "Updated topic title: \(title)"
        case "route":
            return formatFeishuRoute(value)
        case "schedule.list":
            let tasks = value["tasks"] as? [[String: Any]] ?? []
            if tasks.isEmpty { return "No scheduled tasks." }
            return tasks.map { task in
                let id = String((task["id"] as? String ?? "").prefix(8))
                let state = task["state"] as? String ?? ""
                let name = task["name"] as? String ?? ""
                let trigger = task["trigger"] as? String ?? ""
                let tzHint = (task["time_zone"] as? String).flatMap { $0.isEmpty ? nil : "  tz:\($0)" } ?? ""
                let calExpired = (task["calendar_expired"] as? Bool) == true
                let cal: String
                if let calID = task["calendar"] as? String, !calID.isEmpty {
                    cal = calExpired ? "  cal:\(calID)  [calendar expired]" : "  cal:\(calID)"
                } else {
                    cal = ""
                }
                let targetHint: String
                if let rawTarget = task["target"] as? String, !rawTarget.isEmpty {
                    let displayTarget = rawTarget == "direct" ? "dm" : rawTarget
                    targetHint = "  target:\(displayTarget)"
                } else {
                    targetHint = ""
                }
                let silentHint = (task["silent"] as? Bool) == true ? "  [silent]" : ""
                let lastOutcomeHint = (task["last_run_outcome"] as? String).flatMap { $0.isEmpty ? nil : "  last:\($0)" } ?? ""
                let statsHint: String
                if let stats = task["stats"] as? [String: Any] {
                    let dispatched = (stats["dispatched"] as? NSNumber)?.intValue ?? 0
                    let completed = (stats["completed"] as? NSNumber)?.intValue ?? 0
                    let failed = (stats["failed"] as? NSNumber)?.intValue ?? 0
                    let skipped = (stats["skipped"] as? NSNumber)?.intValue ?? 0
                    let missed = (stats["missed"] as? NSNumber)?.intValue ?? 0
                    let streak = (stats["consecutive_failures"] as? NSNumber)?.intValue ?? 0
                    var parts = [
                        "dispatched=\(dispatched)",
                        "completed=\(completed)",
                        "failed=\(failed)",
                        "skipped=\(skipped)",
                        "missed=\(missed)"
                    ]
                    if streak > 0 {
                        parts.append("consecutive_failures=\(streak)")
                    }
                    statsHint = "  stats:\(parts.joined(separator: ","))"
                } else {
                    statsHint = ""
                }
                let next = (task["next_run_at"] as? String).map { "  next:\($0)" } ?? ""
                return "\(id)  [\(state)]  \(name)  (\(trigger))\(tzHint)\(cal)\(targetHint)\(silentHint)\(lastOutcomeHint)\(statsHint)\(next)"
            }.joined(separator: "\n")
        case "schedule.show":
            guard let task = value["task"] as? [String: Any] else { return "" }
            var lines: [String] = []
            lines.append("ID: \(task["id"] as? String ?? "")")
            lines.append("Name: \(task["name"] as? String ?? "")")
            lines.append("State: \(task["state"] as? String ?? "")")
            let triggerSummary = task["trigger"] as? String ?? ""
            let triggerKind = task["trigger_kind"] as? String ?? ""
            lines.append("Trigger: \(triggerSummary)" + (triggerKind.isEmpty ? "" : " (\(triggerKind))"))
            if let tz = (value["effective_time_zone"] as? String) ?? (task["time_zone"] as? String), !tz.isEmpty {
                switch value["time_zone_source"] as? String {
                case "default":
                    lines.append("Time Zone: \(tz) (default)")
                case "system":
                    lines.append("Time Zone: \(tz) (system)")
                default:
                    lines.append("Time Zone: \(tz)")
                }
            }
            if let cal = task["calendar"] as? String, !cal.isEmpty {
                let dayType = task["calendar_day_type"] as? String ?? ""
                let isExpired = (value["calendar_expired"] as? Bool) == true
                    || (task["calendar_expired"] as? Bool) == true
                let covEnd = (value["calendar_coverage_end"] as? String)
                    ?? (task["calendar_coverage_end"] as? String)
                var suffix = dayType.isEmpty ? "" : " (\(dayType))"
                if isExpired {
                    if let covEnd, !covEnd.isEmpty {
                        suffix += " [calendar expired: ended \(covEnd)]"
                    } else {
                        suffix += " [calendar expired]"
                    }
                }
                lines.append("Calendar: \(cal)\(suffix)")
            }
            lines.append("Mode: \(task["delivery_mode"] as? String ?? "")")
            lines.append("Agent: \(task["agent"] as? String ?? "")")
            if let command = task["agent_command"] as? String, !command.isEmpty {
                lines.append("Agent Command: \(command)")
            }
            if let model = task["model"] as? String, !model.isEmpty {
                lines.append("Model: \(model)")
            }
            if let effort = task["effort"] as? String, !effort.isEmpty {
                lines.append("Effort: \(effort)")
            }
            lines.append("Working Directory: \(task["working_directory"] as? String ?? "")")
            let rawTarget = (task["target"] as? String) ?? "inherit"
            let displayTarget = rawTarget == "direct" ? "dm" : rawTarget
            if rawTarget == "inherit", let resolved = value["resolved_target"] as? String, !resolved.isEmpty {
                let displayResolved = resolved == "direct" ? "dm" : resolved
                lines.append("Target: inherit (resolved: \(displayResolved))")
            } else {
                lines.append("Target: \(displayTarget)")
            }
            if let tpl = task["title_template"] as? String, !tpl.isEmpty {
                lines.append("Title Template: \(tpl)")
            } else if let effTpl = value["effective_title_template"] as? String, !effTpl.isEmpty {
                lines.append("Title Template: (default: \(effTpl))")
            }
            let nextRun = (value["next_run_at"] as? String) ?? (task["next_run_at"] as? String)
            lines.append("Next Run: \(nextRun ?? "none")")
            if let nextTitle = value["next_title_preview"] as? String, !nextTitle.isEmpty {
                lines.append("Next Title Preview: \(nextTitle)")
            }
            if let calCheck = value["calendar_check"] as? String, !calCheck.isEmpty {
                lines.append("Calendar Check: \(calCheck)")
            }
            let silent = (task["silent"] as? Bool) ?? false
            lines.append("Silent: \(silent ? "true" : "false")")
            let missedAlert = (task["missed_alert"] as? Bool) ?? true
            lines.append("Missed Alert: \(missedAlert ? "true" : "false")")
            if let hoursNum = task["tab_idle_close_hours"] as? NSNumber {
                lines.append("Tab Idle Close Hours: \(formatScheduleHours(hoursNum.doubleValue))")
            } else if let effHours = value["effective_tab_idle_close_hours"] as? NSNumber {
                lines.append("Tab Idle Close Hours: \(formatScheduleHours(effHours.doubleValue)) (default)")
            }
            if let pre = task["precondition"] as? [String: Any] {
                let preEnabled = (pre["enabled"] as? Bool) ?? true
                let script = (pre["script"] as? String) ?? ""
                lines.append("Precondition: \(preEnabled ? "enabled" : "disabled")")
                lines.append(script)
            } else {
                lines.append("Precondition: none")
            }
            if let lastRun = task["last_run_at"] as? String, !lastRun.isEmpty {
                let outcome = (task["last_run_outcome"] as? String).map { " [\($0)]" } ?? ""
                let summary = (task["last_run_summary"] as? String).map { " \($0)" } ?? ""
                lines.append("Last Run: \(lastRun)\(outcome)\(summary)")
            }
            if let stats = task["stats"] as? [String: Any] {
                let dispatched = (stats["dispatched"] as? NSNumber)?.intValue ?? 0
                let completed = (stats["completed"] as? NSNumber)?.intValue ?? 0
                let failed = (stats["failed"] as? NSNumber)?.intValue ?? 0
                let skipped = (stats["skipped"] as? NSNumber)?.intValue ?? 0
                let missed = (stats["missed"] as? NSNumber)?.intValue ?? 0
                let streak = (stats["consecutive_failures"] as? NSNumber)?.intValue ?? 0
                lines.append("Stats: dispatched=\(dispatched) completed=\(completed) failed=\(failed) skipped=\(skipped) missed=\(missed) consecutive_failures=\(streak)")
                if let lastMissed = stats["last_missed_at"] as? String, !lastMissed.isEmpty {
                    lines.append("Last Missed: \(lastMissed)")
                }
                if let alertSent = stats["failure_alert_sent_at"] as? String, !alertSent.isEmpty {
                    lines.append("Failure Alert Sent: \(alertSent)")
                }
            }
            if let created = task["created_at"] as? String, !created.isEmpty {
                lines.append("Created: \(created)")
            }
            if let updated = task["updated_at"] as? String, !updated.isEmpty {
                lines.append("Updated: \(updated)")
            }
            lines.append("Prompt:")
            lines.append(task["prompt"] as? String ?? "")
            return lines.joined(separator: "\n")
        case "schedule.defaults":
            guard let defaults = value["defaults"] as? [String: Any] else { return "" }
            let rawTarget = (defaults["target"] as? String) ?? "direct"
            let displayTarget = rawTarget == "direct" ? "dm" : rawTarget
            let titleTpl = (defaults["title_template"] as? String) ?? ""
            let hoursText: String
            if let hoursNum = defaults["tab_idle_close_hours"] as? NSNumber {
                hoursText = formatScheduleHours(hoursNum.doubleValue)
            } else {
                hoursText = ""
            }
            let maxRunText: String
            if let maxRunNum = defaults["max_run_hours"] as? NSNumber {
                maxRunText = formatScheduleHours(maxRunNum.doubleValue)
            } else {
                maxRunText = ""
            }
            let thresholdText: String
            if let threshNum = defaults["failure_alert_threshold"] as? NSNumber {
                thresholdText = String(threshNum.intValue)
            } else {
                thresholdText = ""
            }
            var lines: [String] = [
                "Default Target: \(displayTarget)",
                "Default Title Template: \(titleTpl)"
            ]
            if let tz = defaults["time_zone"] as? String, !tz.isEmpty {
                lines.append("Default Time Zone: \(tz)")
            } else if let effectiveTZ = defaults["effective_time_zone"] as? String, !effectiveTZ.isEmpty {
                lines.append("Default Time Zone: system (\(effectiveTZ))")
            } else {
                lines.append("Default Time Zone: system")
            }
            if !hoursText.isEmpty { lines.append("Tab Idle Close Hours: \(hoursText)") }
            if !maxRunText.isEmpty { lines.append("Max Run Hours: \(maxRunText)") }
            if !thresholdText.isEmpty { lines.append("Failure Alert Threshold: \(thresholdText)") }
            if let dedicated = defaults["dedicated_workspace"] as? Bool {
                lines.append("Dedicated Workspace: \(dedicated ? "on" : "off")")
            }
            if let workspaceName = defaults["workspace_name"] as? String, !workspaceName.isEmpty {
                lines.append("Workspace Name: \(workspaceName)")
            }
            if let sessionID = defaults["dedicated_workspace_id"] as? String, !sessionID.isEmpty {
                let isOpen = (defaults["dedicated_workspace_open"] as? Bool) == true
                lines.append("Dedicated Workspace Session: \(sessionID) (\(isOpen ? "open" : "closed"))")
            } else if defaults["dedicated_workspace"] != nil {
                lines.append("Dedicated Workspace Session: none")
            }
            return lines.joined(separator: "\n")
        case "schedule.calendars":
            let calendars = value["calendars"] as? [[String: Any]] ?? []
            var lines = calendars.map { cal -> String in
                let id = cal["id"] as? String ?? ""
                let rawSource = (cal["source"] as? String) ?? (cal["kind"] as? String ?? "")
                let sourceLabel: String
                switch rawSource {
                case "builtin": sourceLabel = "builtin"
                case "auto_updated", "auto": sourceLabel = "auto-updated"
                case "local", "custom": sourceLabel = "custom"
                default: sourceLabel = rawSource
                }
                let label = cal["label"] as? String ?? id
                let coverageText: String
                if let start = cal["coverage_start"] as? String, !start.isEmpty,
                   let end = cal["coverage_end"] as? String, !end.isEmpty {
                    coverageText = "  coverage:\(start)..\(end)"
                } else {
                    coverageText = ""
                }
                let statusText: String
                if let err = cal["error"] as? String, !err.isEmpty {
                    statusText = "  error:\(err)"
                } else {
                    let status = cal["status"] as? String ?? ""
                    let date = cal["date"] as? String ?? ""
                    let combined = [date, status].filter { !$0.isEmpty }.joined(separator: " ")
                    statusText = combined.isEmpty ? "" : "  \(combined)"
                }
                return "\(id)  [\(sourceLabel)]  \(label)\(coverageText)\(statusText)"
            }
            if let autoUpdate = value["auto_update"] as? [String: Any] {
                let enabled = (autoUpdate["enabled"] as? Bool) ?? true
                let outcome = autoUpdate["outcome"] as? String ?? "never_checked"
                let lastChecked = autoUpdate["last_checked_at"] as? String ?? "never"
                let covEnd = autoUpdate["coverage_end"] as? String
                let detail = autoUpdate["detail"] as? String ?? ""
                var parts: [String] = [
                    "Auto-update: \(enabled ? "enabled" : "disabled")",
                    "result=\(outcome)",
                    "last_check=\(lastChecked)"
                ]
                if let covEnd, !covEnd.isEmpty {
                    parts.append("coverage_end=\(covEnd)")
                }
                if !detail.isEmpty {
                    parts.append("(\(detail))")
                }
                if !lines.isEmpty {
                    lines.append("")
                }
                lines.append(parts.joined(separator: "  "))
            }
            return lines.joined(separator: "\n")
        case "schedule.runs":
            let runs = value["runs"] as? [[String: Any]] ?? []
            if runs.isEmpty { return "No schedule runs recorded." }
            return runs.map { run in
                let started = run["started_at"] as? String ?? ""
                let name = run["task_name"] as? String ?? ""
                let outcome = run["outcome"] as? String ?? ""
                let runNum = (run["run_number"] as? NSNumber).map { " #\($0.intValue)" } ?? ""
                let scheduledFor = (run["scheduled_for"] as? String).flatMap { $0.isEmpty ? nil : "  scheduled:\($0)" } ?? ""
                let completedAt = (run["completed_at"] as? String).flatMap { $0.isEmpty ? nil : "  completed:\($0)" } ?? ""
                let detail = run["detail"] as? String ?? ""
                let detailSuffix = detail.isEmpty ? "" : "  \(detail)"
                return "\(started)  [\(outcome)]  \(name)\(runNum)\(scheduledFor)\(completedAt)\(detailSuffix)"
            }.joined(separator: "\n")
        case "schedule.add", "schedule.update", "schedule.pause", "schedule.resume", "schedule.delete":
            if let task = value["task"] as? [String: Any] {
                let id = String((task["id"] as? String ?? "").prefix(8))
                let state = task["state"] as? String ?? ""
                let name = task["name"] as? String ?? ""
                let next = (task["next_run_at"] as? String).map { "  next:\($0)" } ?? ""
                return "\(id)  [\(state)]  \(name)\(next)"
            }
            return ""
        case "schedule.run":
            if let run = value["run"] as? [String: Any] {
                let outcome = run["outcome"] as? String ?? ""
                let name = run["task_name"] as? String ?? ""
                let runNum = (run["run_number"] as? NSNumber).map { " #\($0.intValue)" } ?? ""
                let detail = run["detail"] as? String ?? ""
                return "[\(outcome)]  \(name)\(runNum)  \(detail)"
            }
            return ""
        default:
            return ""
        }
    }

    private static func formatScheduleHours(_ hours: Double) -> String {
        if hours == 0 {
            return "0 (disabled)"
        }
        if hours.rounded() == hours {
            return String(Int(hours))
        }
        return String(hours)
    }
}
