import Foundation

extension Workspace {
    var stopCommand: Command? {
        guard let t = thread, permissions.interrupt else { return nil }
        let window = t.windowLinked == true
        return Command(
            threadId: t.id, op: window ? "window-interrupt" : "interrupt",
            turnId: window ? t.windowTurnId : t.activeTurnId, desktopWindow: window ? true : nil,
            requireAppServer: t.connectionMode == "appServer" ? true : nil, confirmed: true)
    }
    func message(_ queue: Bool = false) -> Command? {
        guard let thread else { return nil }
        return draft.message(for: thread, permissions: permissions, queue: queue)
    }
    func attach(_ file: Attachment, to id: String?) {
        guard !closed, !busy, selected == id, !locked, draft.files.count < 8 else {
            file.remove()
            problem = "请确认当前聊天，每条消息最多 8 个文件。"
            return
        }
        draft.files.append(file)
    }
    func create(base: String, name: String) async {
        guard available, catalog.canCreateThreads == true,
            let original = catalog.threads.first(where: { $0.id == base })
        else { return }
        busy = true
        do {
            var row = original
            row.name = name.isEmpty ? "新聊天" : name
            if let api {
                let result: Receipt = try await api.post("threads/new", ["baseThreadId": base, "name": name])
                guard let id = result.id else { throw Failure("未返回聊天编号，请刷新列表。") }
                row.id = id
            } else if demo {
                row.id = UUID().uuidString
                demoStates[row.id] = Self.demoChat(row, [])
            } else {
                throw CancellationError()
            }
            busy = false
            guard !closed, !locked, catalog.threads.contains(where: { $0.id == base }) else { return }
            catalog.threads.removeAll { $0.id == row.id }
            catalog.threads.insert(row, at: 0)
            panel = nil
            search = ""
            choose(row.id, open: false)
        } catch {
            busy = false
            self.error(error)
        }
    }

    func run(_ action: Command, sending: Bool = false) async {
        guard available, selected == action.threadId, let before = thread, !closed else { return }
        let queue = ["queue", "window-queue"].contains(action.op)
        if sending && action != message(queue) || action.op.hasSuffix("interrupt") && action != stopCommand {
            problem = "任务状态已变化，请重新确认。"
            return
        }
        if !demo && !consent && (sending || action.op == "answer") {
            transfer = action
            return
        }
        busy = true
        defer { busy = false }
        var ids: [String] = []
        let files = sending ? draft.files : []
        do {
            var cmd = action
            let receipt: Receipt
            if let api {
                for file in files { ids.append(try await api.upload(file, to: action.threadId)) }
                guard !closed, online, !locked, selected == cmd.threadId,
                    before.connectionMode == thread?.connectionMode,
                    !sending || message(queue) == cmd
                else { throw Failure("会话已变化，已取消发送。") }
                if !ids.isEmpty { cmd.attachmentIds = ids }
                receipt = try await api.post("command", cmd)
            } else if demo {
                simulate(cmd)
                receipt = Receipt()
            } else {
                throw CancellationError()
            }
            guard !closed, !locked, selected == action.threadId else { return }
            if sending {
                files.forEach { $0.remove() }
                draft = Draft(next: cmd.op == "start" ? nil : draft.next)
                if receipt.delivery == "draft" {
                    notice = "已放入电脑草稿，尚未发送"
                } else if queue || receipt.delivery == "queued" || receipt.via == "protocolQueue" {
                    notice = "已加入队列"
                } else {
                    notice = demo ? "本机演示，未发送到电脑" : "已发送"
                }
            } else {
                panel = nil
                notice = "操作已提交"
            }
            if !demo { restart() }
        } catch {
            if let api {
                for id in ids { try? await api.delete("attachments", ["threadId": action.threadId, "id": id]) }
            }
            self.error(error)
        }
    }
}

extension Computer {
    static var sample: Self { Computer(name: "演示工作区", deviceId: "demo", address: "", fingerprint: "", token: "") }
}

extension Workspace {
    static func demoChat(_ row: Chat, _ turns: [Turn]) -> SessionState {
        SessionState(
            id: row.id, name: row.name, connectionMode: "demo", model: "演示模型", reasoningEffort: "medium",
            ready: true, writable: true, projectFiles: true,
            capabilities: [
                "start": true, "steer": true, "interrupt": true, "model": true, "attachments": true, "queue": true,
                "answer": true, "approvals": true,
            ], turns: turns)
    }
    func loadDemo() {
        let a = Chat(id: "a", name: "优化离线阅读体验", groupId: "reader", groupName: "阅读器")
        let b = Chat(id: "b", name: "确认同步策略", groupId: "reader", groupName: "阅读器")
        let c = Chat(id: "c", name: "准备发布说明", groupId: "release", groupName: "版本发布")
        catalog = Catalog(threads: [a, b, c], canCreateThreads: true)
        demoStates[a.id] = Self.demoChat(
            a,
            [
                Turn(
                    id: "1",
                    timeline: [
                        Event(type: "user", text: "离线时怎么让读者继续看文章？"),
                        Event(type: "message", text: "我会先检查文章缓存和图片加载。", phase: "commentary"),
                        Event(
                            type: "tool", title: "运行测试", input: "swift test --filter ReadingCache",
                            output: "6 tests passed"),
                        Event(
                            type: "message",
                            text:
                                "## 离线阅读\n已把收藏文章保存在设备上。断网时，读者可以继续阅读，联网后再同步进度。\n\n**验证结果**\n- 正文和插图都能离线打开\n- 切换网络时保留阅读位置\n- 删除收藏会同步清理缓存"
                        ),
                    ], status: "completed", durationMs: 12400)
            ])
        var review = Self.demoChat(
            b,
            [
                Turn(
                    id: "2",
                    timeline: [
                        Event(type: "user", text: "帮我设置阅读进度同步。"), Event(type: "message", text: "请确认允许使用的网络。"),
                    ])
            ])
        review.activeTurnId = "2"
        review.questions = [
            Prompt(
                id: "q", turnId: "2",
                questions: [
                    .init(
                        id: "net", title: "何时同步阅读进度？", options: [.init(label: "仅 Wi-Fi"), .init(label: "任何网络")],
                        isOther: true)
                ])
        ]
        review.queuedMessages = [Queued(id: "1", text: "更新帮助文档", removable: true)]
        demoStates[b.id] = review
        var approval = Self.demoChat(
            c, [Turn(id: "3", timeline: [Event(type: "message", text: "发布说明已准备好，请确认修改。")])])
        approval.activeTurnId = "3"
        approval.approvals = [
            Prompt(
                id: "file", turnId: "3", kind: "file", changes: [.init(path: "CHANGELOG.md", diff: "+ 新增离线阅读")],
                decisions: ["accept", "decline"])
        ]
        demoStates[c.id] = approval
        usage = Usage(
            primary: .init(remainingPercent: 82, windowDurationMins: 300),
            secondary: .init(remainingPercent: 64, windowDurationMins: 10080))
        online = true
        status = "仅本机模拟"
    }
    func simulate(_ cmd: Command) {
        guard var state = thread else { return }
        switch cmd.op {
        case "queue":
            state.queuedMessages =
                (state.queuedMessages ?? []) + [Queued(id: UUID().uuidString, text: cmd.text, removable: true)]
        case "queue-remove": state.queuedMessages?.removeAll { $0.id == cmd.messageId }
        default:
            let user = [
                cmd.text, cmd.answers?.values.first?.answers.first, cmd.decision,
                cmd.op == "interrupt" ? "停止任务" : nil,
            ].compactMap { $0 }.joined()
            let files = draft.files.map(\.name).joined(separator: "、")
            state.turns?.append(
                Turn(
                    id: UUID().uuidString,
                    timeline: [
                        Event(type: "user", text: [user, files].filter { !$0.isEmpty }.joined(separator: "\n")),
                        Event(type: "message", text: "演示操作已完成。连接 Mac 后可以在这里查看实际执行结果。"),
                    ]))
            state.activeTurnId = nil
            state.questions = nil
            state.approvals = nil
        }
        thread = state
        demoStates[state.id] = state
        turns = state.turns ?? []
    }
}
