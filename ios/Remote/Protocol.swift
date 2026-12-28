import Foundation

struct Failure: LocalizedError {
    let message: String
    var status: Int = 0
    init(_ message: String, _ status: Int = 0) {
        self.message = message
        self.status = status
    }
    var errorDescription: String? { message }
}

struct Chat: Sendable, Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var groupId, groupName: String?
    var updatedAt: Double?
    var pinned: Bool?
}

struct RemoteFile: Sendable, Codable, Identifiable, Hashable {
    let id, name: String
    var kind: String?
}

struct Event: Sendable, Codable, Equatable {
    let type: String
    var text, phase, delivery, title, agentName, activityLabel, actionLabel, status, input, output: String?
    var exitCode: Int?
    var truncated: Bool?
    var quotes: [String]?
    var files: [RemoteFile]?
    var commands: [Event]?
    var isWork: Bool { type == "tool" || (phase == "commentary" && delivery != "async") }
}

struct WorkRow: Identifiable {
    let id: Int
    let event: Event
    var count = 1

    static func grouped(_ events: [Event]) -> [WorkRow] {
        var result = [WorkRow]()
        for (index, event) in events.enumerated() {
            if event.type == "tool", event.commands == nil, event.input == nil, event.output == nil,
                event.exitCode == nil, event.text == nil, event.quotes == nil, event.files == nil,
                event.truncated != true, result.last?.event == event
            {
                result[result.count - 1].count += 1
            } else {
                result.append(WorkRow(id: index, event: event))
            }
        }
        return result
    }
}

struct Turn: Sendable, Codable, Identifiable, Equatable {
    let id: String
    var timeline: [Event]?
    var input, status, failureReason: String?
    var agentMessages: [String]?
    var durationMs, startedAtMs, completedAtMs: Double?
    var events: [Event] {
        var rows = timeline ?? []
        if let input, !input.isEmpty, !rows.contains(where: { $0.type == "user" }) {
            rows.insert(Event(type: "user", text: input), at: 0)
        }
        if !rows.contains(where: { $0.type == "message" }) {
            rows += (agentMessages ?? []).map { Event(type: "message", text: $0) }
        }
        return rows
    }

    // An independent history reader can report "interrupted" while the desktop is
    // writing this turn. Show the recorded update without inferring runtime access.
    var latestProgress: String? {
        guard completedAtMs == nil, durationMs == nil, status != "completed", status != "failed" else {
            return nil
        }
        for event in (timeline ?? []).reversed() {
            guard event.isWork else { break }
            guard event.type == "message", let text = event.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty, !text.hasPrefix("::browser-complete{")
            else { continue }
            return text
        }
        return nil
    }
}

struct Prompt: Sendable, Decodable, Identifiable {
    struct Choice: Sendable, Decodable {
        let label: String
        var description: String?
    }
    struct Question: Sendable, Decodable, Identifiable {
        let id, title: String
        var options: [Choice]?
        var isSecret, isOther: Bool?
        var placeholder: String?
    }
    struct Change: Sendable, Decodable {
        let path: String
        var diff: String?
    }
    let id, turnId: String
    var questions: [Question]?
    var readOnly, submitting: Bool?
    var kind, reason, cwd, command: String?
    var changes: [Change]?
    var decisions: [String]?
}

struct Queued: Sendable, Decodable, Identifiable {
    let id: String
    var text, prompt: String?
    var removable: Bool?
}

struct SessionState: Sendable, Decodable, Identifiable {
    struct Activity: Sendable, Decodable { var label, summary: String? }
    struct Attention: Sendable, Decodable { let title: String }
    var id: String
    var name, connectionMode, connectionNotice, runtimeStatus, model, reasoningEffort: String?
    var ready, writable, historyReady, metadataOnly, macSubmit, projectFiles: Bool?
    var windowLinked, windowMinimized, windowPending, windowBlocked, windowBusy, windowDraft, windowPermission,
        protocolQueue, streaming: Bool?
    var activeTurnId, windowTurnId, streamReply, turnProgress, windowReply: String?
    var activity, recordedActivity: Activity?
    var capabilities: [String: Bool]?
    var questions, approvals: [Prompt]?
    var attentionRequests: [Attention]?
    var queuedMessages: [Queued]?
    var turns: [Turn]?
    var turnOrder: [String]?

    var waiting: Bool {
        !(questions ?? []).isEmpty || !(approvals ?? []).isEmpty || !(attentionRequests ?? []).isEmpty
    }
    var live: Bool { ready == true && connectionMode != "offline" && metadataOnly != true }
    var working: Bool {
        live ? activeTurnId != nil || runtimeStatus == "active" : windowBusy == true || recordedActivity != nil
    }
    var route: String {
        if windowPending == true { return "等待窗口更新" }
        if windowLinked == true { return windowMinimized == true ? "最小化同步" : "桌面窗口同步" }
        if live {
            switch connectionMode {
            case "appServer": return "Codex 协议直连"
            case "macRun": return "Mac 实时执行"
            default: return "桌面已连接"
            }
        }
        if macSubmit == true { return working ? "记录同步 · 最近有活动" : "记录同步 · Mac 可提交" }
        return historyReady == true ? "仅查看历史" : "等待桌面连接"
    }
    var reply: String? {
        guard
            let text = [streamReply, turnProgress, windowReply].compactMap({ $0 }).first(where: { !$0.isEmpty }),
            turns?.last?.timeline?.contains(where: {
                $0.type == "message" && $0.text == text && (windowBusy != true || $0.phase != "commentary")
            }) != true
        else { return nil }
        return text
    }
}

struct Snapshot: Sendable, Decodable {
    var version: UInt64
    var deviceId: String
    var threads: [SessionState]
    var desktopVersion, dictation, sync: String?
    var macOffline: Bool?
    var baseVersion: UInt64?
    var connectionAddresses: [String: String]?

    // A cached transcript is never a candidate baseline for a live patch.
    func merged(with prior: Snapshot?) -> Snapshot? {
        guard let sync else { return self }
        guard let prior, deviceId == prior.deviceId, baseVersion == prior.version, version > prior.version else {
            return nil
        }
        var result = self
        if sync == "idle" {
            guard threads.isEmpty, prior.threads.count == 1, prior.threads[0].metadataOnly != true else {
                return nil
            }
            result.threads = prior.threads
            return result
        }
        guard threads.count == 1, threads[0].metadataOnly != true else { return nil }
        let patch = threads[0]
        guard var previous = prior.threads.first(where: { $0.id == patch.id && $0.metadataOnly != true })
        else {
            return nil
        }
        switch sync {
        case "stream":
            guard previous.live, previous.streaming == true, previous.connectionMode == "appServer",
                previous.activeTurnId != nil, previous.activeTurnId == patch.activeTurnId,
                patch.streamReply != nil
            else { return nil }
            previous.streamReply = patch.streamReply
        case "window":
            guard !previous.live, previous.windowLinked == true, previous.windowBusy == true,
                patch.connectionMode == "window", patch.windowLinked == true, patch.windowBusy == true
            else { return nil }
            previous.windowReply = patch.windowReply
            previous.windowMinimized = patch.windowMinimized
            previous.windowBlocked = true
            previous.windowDraft = patch.windowDraft
            previous.recordedActivity = patch.recordedActivity
            previous.connectionNotice = patch.connectionNotice
        case "delta":
            guard let order = patch.turnOrder, let changes = patch.turns else { return nil }
            let ids = Set(order)
            guard ids.count == order.count, Set(changes.map(\.id)).count == changes.count,
                changes.allSatisfy({ ids.contains($0.id) })
            else {
                return nil
            }
            var byID = Dictionary(
                (previous.turns ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            for turn in changes { byID[turn.id] = turn }
            let rows = order.compactMap { byID[$0] }
            guard rows.count == order.count else { return nil }
            previous = patch
            previous.turns = rows
        default: return nil
        }
        result.threads[0] = previous
        return result
    }
}

struct Permissions: Equatable {
    var send: String?
    var queue = false, interrupt = false, model = false, attachments = false, queueAttachments = false
    var approve = false, answer = false, compact = false
    init(_ state: SessionState?, online: Bool) {
        guard online, let t = state, t.metadataOnly != true else { return }
        if t.macSubmit == true && !t.live {
            if t.windowLinked == true && t.windowBusy == true {
                guard let turn = t.windowTurnId, !turn.isEmpty else { return }
                send = t.windowDraft == false ? "window-follow-up" : nil
                queue = t.protocolQueue == true
                interrupt = true
            } else {
                send =
                    t.recordedActivity != nil || t.windowBlocked == true || t.windowPending == true ? nil : "start"
                attachments = true
                model = t.windowLinked != true
            }
            return
        }
        guard t.live, let cap = t.capabilities else { return }
        let active = t.activeTurnId != nil
        let op = active ? "steer" : "start"
        if cap[op] == true { send = op }
        interrupt = active && cap["interrupt"] == true
        compact = !active && cap["compact"] == true
        queue = active && cap["queue"] == true
        model = cap["model"] == true
        attachments = cap["attachments"] == true
        queueAttachments = cap["queueAttachments"] == true
        answer = cap["answer"] == true
        approve = cap["approvals"] == true
    }
}

struct Command: Sendable, Encodable, Equatable {
    struct Answers: Sendable, Encodable, Equatable { let answers: [String] }
    var threadId, op: String
    var turnId, text, skillId, model, effort, serviceTier, messageId, requestId, decision: String?
    var desktopWindow, requireAppServer, confirmed: Bool?
    var attachmentIds: [String]?
    var answers: [String: Answers]?
}

struct Skill: Sendable, Decodable, Identifiable {
    let id, name: String
    var description: String?
}
struct ModelList: Sendable, Decodable {
    struct Model: Sendable, Decodable {
        struct Tier: Sendable, Decodable { let id: String }
        let model: String
        var displayName, defaultEffort: String?
        var efforts: [String]?
        var serviceTiers: [Tier]?
    }
    struct Selected: Sendable, Decodable { var model, effort, serviceTier: String? }
    var models: [Model]
    var modelSelectionMode, label: String?
    var current: Selected?
}
struct Directory: Sendable, Decodable {
    struct Entry: Sendable, Decodable {
        let name: String
        let dir: Bool
    }
    let rows: [Entry]
    var truncated: Bool?
}
struct Usage: Sendable, Decodable {
    struct Window: Sendable, Decodable {
        let remainingPercent: Double
        var windowDurationMins: Int?
        var resetsAt: Double?
    }
    var primary, secondary: Window?
    var stale: Bool?
}
struct Catalog: Sendable, Codable {
    var threads: [Chat]
    var canCreateThreads: Bool?
}
struct Receipt: Sendable, Decodable {
    var id, delivery, via, selected, desktopError, grant, text: String?
    var opening, passwordRequired: Bool?
}
struct CommandList: Sendable, Decodable {
    struct Item: Sendable, Decodable { var name, action, description: String }
    var commands: [Item]
    var skills: [Skill]?
}
struct History: Sendable, Decodable { var thread: SessionState }
