import SwiftUI
import UserNotifications

@MainActor @Observable final class Library {
    var computers: [Computer] = []
    var current: Workspace?
    var problem: String?
    var ready = false
    init(testing: Bool = false) {
        if testing { return }
        Attachment.clear()
        reload()
    }
    func reload() {
        do {
            computers = try Keychain.load()
            ready = true
        } catch { problem = error.localizedDescription }
    }
    func save(_ computer: Computer) throws {
        let next = [computer] + computers.filter { $0.id != computer.id }
        try Keychain.save(next)
        computers = next
    }
    func forget(_ computer: Computer) {
        do {
            let next = computers.filter { $0.id != computer.id }
            try Keychain.save(next)
            computers = next
            Task { await TranscriptCache.shared.purge(computer.id) }
            if current?.computer.id == computer.id { leave() }
        } catch { problem = error.localizedDescription }
    }
    func open(_ computer: Computer, demo: Bool = false) {
        current = Workspace(computer, library: self, demo: demo)
    }
    func leave() {
        if current?.computer.temporary == true, let api = current?.api {
            Task { try? await api.delete("session") }
        }
        current?.close()
        current = nil
        Attachment.clear()
    }
}

enum Panel: String, Identifiable {
    case settings, usage, create, commands, models, project, controls, voice, status, search, devices
    var id: String { rawValue }
}

@MainActor @Observable final class Workspace {
    unowned let library: Library
    var computer: Computer
    let demo: Bool
    private(set) var api: Gateway?
    var catalog = Catalog(threads: [])
    var selected: String?
    var thread: SessionState?
    var turns: [Turn] = []
    var drafts: [String: Draft] = [:]
    var draft: Draft {
        get { drafts[selected ?? ""] ?? Draft() }
        set { if let selected { drafts[selected] = newValue } }
    }
    var row: Chat? { catalog.threads.first { $0.id == selected } }
    var usage = Usage()
    var version = ""
    var macOffline = false
    var codexVoice = false
    var online = false
    var locked = false
    var busy = false
    var opening = false
    var problem: String?
    var notice: String?
    var panel: Panel?
    var status = "正在连接"
    var lastSync: Date?
    var retryAt: Date?
    private var lastUsage: Date?
    private var usageRequest: UUID?
    var search = ""
    var revision = UUID()
    var column = NavigationSplitViewColumn.sidebar
    var demoStates: [String: SessionState] = [:]
    var openDesktop = false
    var closed = false
    var consent = false
    var transfer: Command?
    var permissions: Permissions { Permissions(thread, online: online && !opening && !locked) }
    var canCache: Bool {
        !demo && computer.temporary != true && computer.cache && !computer.passwordRequired && !locked
    }
    var subtitle: String {
        if demo { return "本机演示" }
        if !online { return turns.isEmpty ? status : "缓存只读" }
        if opening { return "正在切换 Mac 会话" }
        guard let thread else { return "正在同步" }
        let suffix =
            thread.waiting
            ? " · 等待输入" : thread.working && (thread.live || thread.windowBusy == true) ? " · 执行中" : ""
        return thread.route + suffix
    }
    var available: Bool { online && !busy && !opening }
    init(_ computer: Computer, library: Library, demo: Bool) {
        self.computer = computer
        self.library = library
        self.demo = demo
        if demo {
            loadDemo()
        } else {
            api = Gateway(address: computer.address, fingerprint: computer.fingerprint, token: computer.token)
        }
    }
    func close() {
        closed = true
        revision = UUID()
        api = nil
        drafts = [:]
        turns = []
        panel = nil
    }
    func updateComputer(_ value: Computer) {
        do {
            if value.temporary != true { try library.save(value) }
            computer = value
        } catch { problem = error.localizedDescription }
    }
    func setCache(_ value: Bool) {
        var copy = computer
        copy.cache = value
        updateComputer(copy)
        if !value {
            cachedCatalog = nil
            cachedUpdates = [:]
            Task { await TranscriptCache.shared.purge(computer.id) }
        }
        restart()
    }
    func restart(open: Bool = false) {
        guard !demo, !closed else { return }
        openDesktop = open
        revision = UUID()
        online = false
        opening = false
        retryAt = nil
        status = "正在连接"
    }
    func choose(_ id: String, open: Bool = true) {
        guard !busy, !locked else { return }
        if selected != id {
            lastSync = nil
            transfer = nil
            turns = []
            thread = nil
        }
        selected = id
        column = .detail
        if demo {
            thread = demoStates[id]
            turns = thread?.turns ?? []
            return
        }
        restart(open: open)
    }
    func error(_ error: Error) {
        guard !closed, !Task.isCancelled else { return }
        switch (error as? Failure)?.status {
        case 401:
            library.forget(computer)
            library.problem = "此电脑已撤销授权，请重新配对。"
        case 423:
            transfer = nil
            consent = false
            locked = true
            online = false
            thread = nil
            turns = []
            catalog = Catalog(threads: [])
            panel = nil
            revision = UUID()
            usage = Usage()
            lastSync = nil
            lastUsage = nil
            cachedCatalog = nil
            cachedUpdates = [:]
            notice = nil
            search = ""
            if !computer.passwordRequired {
                var copy = computer
                copy.passwordRequired = true
                copy.cache = false
                updateComputer(copy)
            }
            Task { await TranscriptCache.shared.purge(computer.id) }
        default: problem = error.localizedDescription
        }
    }
    func changeAddress(_ address: String) {
        guard PairCode.validAddress(address) else {
            problem = "请输入 https://IPv4地址:端口"
            return
        }
        var copy = computer
        copy.address = address
        if !copy.addresses.contains(address) { copy.addresses.append(address) }
        updateComputer(copy)
        guard computer.address == address else { return }
        api = Gateway(address: address, fingerprint: computer.fingerprint, token: computer.token)
        locked = false
        restart()
    }
    func unlock(_ password: String) async {
        guard let api, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await api.unlock(password)
            locked = false
            restart()
        } catch { self.error(error) }
    }
    func lock() async {
        guard let api else { return }
        busy = true
        defer { busy = false }
        error(Failure("已锁定", 423))
        do { try await api.lock() } catch { problem = error.localizedDescription }
    }
    func revoke() async {
        guard let api, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await api.delete("session")
            self.api = nil
            library.forget(computer)
        } catch { self.error(error) }
    }
    func refreshUsage() async {
        guard let api, !locked, !closed else { return }
        let rev = revision
        let request = UUID()
        usageRequest = request
        do {
            let next: Usage = try await api.get("usage")
            try check(rev)
            guard usageRequest == request else { return }
            usage = next
            lastUsage = Date()
        } catch {
            guard revision == rev, usageRequest == request, !Task.isCancelled else { return }
            if let code = (error as? Failure)?.status, [401, 423].contains(code) {
                self.error(error)
            } else {
                usage.stale = true
            }
        }
    }
    private func check(_ rev: UUID) throws {
        guard rev == revision, !Task.isCancelled, !closed else { throw CancellationError() }
    }
    func synchronize() async {
        guard let api, !demo, !locked, !closed else { return }
        let rev = revision
        let cache = TranscriptCache.shared
        if canCache {
            if catalog.threads.isEmpty, let saved = await cache.read([Chat].self, computer: computer.id),
                revision == rev
            {
                catalog.threads = saved
            }
            if let selected, turns.isEmpty,
                let saved = await cache.read([Turn].self, computer: computer.id, chat: selected), revision == rev
            {
                turns = saved
            }
        }
        var delay = 1
        while !Task.isCancelled && rev == revision && !closed {
            do {
                let access: Receipt = try await api.get("access")
                try check(rev)
                if let required = access.passwordRequired, required != computer.passwordRequired {
                    var copy = computer
                    copy.passwordRequired = required
                    if required {
                        copy.cache = false
                        cachedCatalog = nil
                        cachedUpdates = [:]
                        await cache.purge(computer.id)
                        try check(rev)
                    }
                    updateComputer(copy)
                }
                try await readCatalog(api, rev)
                try check(rev)
                if let selected {
                    struct Selection: Sendable, Encodable {
                        let threadId: String
                        let openDesktop: Bool
                    }
                    let open = openDesktop
                    openDesktop = false
                    let receipt: Receipt = try await api.post(
                        "select", Selection(threadId: selected, openDesktop: open))
                    try check(rev)
                    guard receipt.selected == selected else { throw Failure("请重新选择聊天") }
                    opening = receipt.opening == true
                    if let message = receipt.desktopError { notice = message }
                }
                let until = Date().addingTimeInterval(6)
                var previous: Snapshot?
                var nextRefresh = Date.distantPast
                var prefetch: Task<Void, Never>?
                defer { prefetch?.cancel() }
                while true {
                    try check(rev)
                    guard let state = try await api.poll(after: previous, listOnly: selected == nil) else {
                        try check(rev)
                        guard previous != nil else { throw Failure("同步数据不完整") }
                        online = false
                        status = "正在重新获取聊天记录"
                        previous = nil
                        continue
                    }
                    try check(rev)
                    guard state.deviceId == computer.deviceId else { throw Failure("电脑标识已变化，请重新配对。", 403) }
                    if let primary = state.connectionAddresses?["primary"], PairCode.validAddress(primary),
                        !computer.addresses.contains(primary)
                    {
                        var copy = computer
                        copy.addresses.append(primary)
                        updateComputer(copy)
                    }
                    if let selected {
                        guard
                            let active = state.threads.first(where: {
                                $0.id == selected && $0.metadataOnly != true
                            }
                            )
                        else { throw Failure("聊天选择已变化，正在重新连接。") }
                        if active.windowLinked == true || active.live || active.windowPermission == true
                            || Date() > until
                        {
                            opening = false
                        }
                        if state.sync != "idle" {
                            if let old = previous?.threads.first(where: { $0.id == selected }) {
                                notify(old, active)
                            }
                            thread = active
                        }
                        if state.sync != "idle", let rows = active.turns, rows != turns {
                            turns = rows
                            if canCache {
                                await cache.save(rows, computer: computer.id, chat: selected)
                                try check(rev)
                            }
                        }
                    }
                    previous = state
                    delay = 1
                    lastSync = Date()
                    retryAt = nil
                    version = state.desktopVersion ?? ""
                    macOffline = state.macOffline == true
                    codexVoice = state.dictation == "codex-realtime"
                    online = true
                    status = "已连接"
                    if nextRefresh <= Date() {
                        if nextRefresh != .distantPast { try await readCatalog(api, rev) }
                        nextRefresh = Date().addingTimeInterval(30)
                        prefetch?.cancel()
                        prefetch = Task { await self.background(api, rev) }
                    }
                }
            } catch {
                guard revision == rev, !Task.isCancelled, !closed else { return }
                online = false
                opening = false
                status = error.localizedDescription
                if let code = (error as? Failure)?.status, [401, 423, 403, 404].contains(code) {
                    self.error(error)
                    return
                }
                retryAt = Date().addingTimeInterval(TimeInterval(delay))
                try? await Task.sleep(for: .seconds(delay))
                guard revision == rev, !Task.isCancelled else { return }
                retryAt = nil
                status = "正在重新连接"
                delay = min(delay * 2, 30)
            }
        }
    }
    private func readCatalog(_ api: Gateway, _ rev: UUID) async throws {
        let next: Catalog = try await api.get("threads")
        try check(rev)
        if canCache, cachedCatalog != next.threads {
            await TranscriptCache.shared.updateCatalog(computer.id, chats: next.threads)
            try check(rev)
            cachedCatalog = next.threads
        }
        applyCatalog(next)
        try check(rev)
    }

    func applyCatalog(_ next: Catalog) {
        let allowed = Set(next.threads.map(\.id))
        for id in Array(drafts.keys) where !allowed.contains(id) {
            drafts.removeValue(forKey: id)?.files.forEach { $0.remove() }
        }
        cachedUpdates = cachedUpdates.filter { allowed.contains($0.key) }
        catalog = next
        if selected != nil, row == nil {
            selected = nil
            thread = nil
            turns = []
            lastSync = nil
            transfer = nil
            panel = nil
            column = .sidebar
            notice = "此聊天已不在授权列表中"
            restart()
        }
    }
    private var cachedCatalog: [Chat]?
    private var cachedUpdates: [String: Double] = [:]
    private func background(_ api: Gateway, _ rev: UUID) async {
        guard revision == rev, !Task.isCancelled else { return }
        if Date().timeIntervalSince(lastUsage ?? .distantPast) >= 30 { await refreshUsage() }
        guard revision == rev, !Task.isCancelled, canCache else { return }
        for row in catalog.threads where row.id != selected {
            if let stamp = row.updatedAt, cachedUpdates[row.id] == stamp { continue }
            guard !Task.isCancelled, revision == rev, canCache else { return }
            do {
                let history: History = try await api.get("history", ["threadId": row.id])
                try check(rev)
                guard history.thread.id == row.id, let rows = history.thread.turns, canCache else { continue }
                await TranscriptCache.shared.save(rows, computer: computer.id, chat: row.id)
                try check(rev)
                cachedUpdates[row.id] = row.updatedAt
            } catch {
                guard revision == rev, !Task.isCancelled else { return }
                if [401, 423].contains((error as? Failure)?.status ?? 0) {
                    self.error(error)
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func notify(_ old: SessionState, _ new: SessionState) {
        guard UserDefaults.standard.bool(forKey: "notify") else { return }
        let content = UNMutableNotificationContent()
        if new.waiting && !old.waiting {
            content.title = "等待回答或授权"
        } else if old.working && !new.working && (new.live || new.windowLinked == true) {
            content.title = "当前任务已结束"
        } else {
            return
        }
        content.body = "打开 Codex Remote 查看详情"
        content.sound = .default
        let request = UNNotificationRequest(identifier: computer.id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
