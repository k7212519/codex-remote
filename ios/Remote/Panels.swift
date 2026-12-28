import SwiftUI

struct PanelView: View {
    @Bindable var session: Workspace
    let panel: Panel
    var body: some View {
        switch panel {
        case .devices: Devices(session: session)
        case .settings: Preferences(session: session)
        case .usage: UsageView(session: session)
        case .create: CreateChat(session: session)
        case .models: ModelPicker(session: session)
        case .commands: Commands(session: session)
        case .controls: Controls(session: session)
        case .voice: VoiceInput(session: session)
        case .project: ProjectFiles(session: session)
        case .status:
            Form {
                LabeledContent("连接", value: session.subtitle)
                if let date = session.lastSync {
                    LabeledContent("上次同步", value: date.formatted(date: .omitted, time: .standard))
                }
                if !session.online { Text(session.status).foregroundStyle(.secondary) }
                if let t = session.thread {
                    if !session.demo, let note = t.connectionNotice { Text(note) }
                    if t.connectionMode == "history" {
                        Label("自动更新 Mac 已记录的消息和操作。逐字回复和任务控制取决于桌面连接。", systemImage: "clock.arrow.circlepath")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if t.windowPermission == true {
                        Label(
                            "如需同步桌面窗口，请在 Mac 的「系统设置 → 隐私与安全性 → 辅助功能」中允许 Codex Remote，再点「重新同步」。",
                            systemImage: "macwindow"
                        )
                        .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if t.windowMinimized == true { Text("最小化时显示已记录的进度，建议使用协议排队。") }
                    LabeledContent("模型", value: t.model ?? "跟随电脑")
                    LabeledContent("思考强度", value: t.reasoningEffort ?? "默认")
                }
                Button("重新同步", systemImage: "arrow.clockwise") {
                    session.panel = nil
                    session.restart()
                }
            }.navigationTitle("聊天状态")
        case .search:
            List(
                session.catalog.threads.filter {
                    session.search.isEmpty
                        || ($0.name + ($0.groupName ?? "")).localizedCaseInsensitiveContains(session.search)
                }
            ) { row in
                Button(row.name, systemImage: "bubble.left") {
                    session.panel = nil
                    session.choose(row.id)
                }
            }.searchable(text: $session.search, prompt: "搜索聊天或项目").navigationTitle("定位聊天")
        }
    }
}

private struct UsageView: View {
    let session: Workspace
    var body: some View {
        List {
            let windows = [session.usage.primary, session.usage.secondary].compactMap { $0 }
            ForEach(Array(windows.enumerated()), id: \.offset) { _, item in
                let minutes = item.windowDurationMins ?? 0
                let title =
                    minutes == 10080
                    ? "每周" : minutes == 0 ? "可用额度" : minutes % 60 == 0 ? "\(minutes / 60) 小时" : "\(minutes) 分钟"
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(title)
                        Spacer()
                        Text("\(Int(item.remainingPercent.rounded()))%").bold()
                    }
                    ProgressView(value: item.remainingPercent, total: 100)
                    if let seconds = item.resetsAt {
                        Text("重置时间 \(Date(timeIntervalSince1970:seconds).formatted())").font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }.padding(.vertical)
            }
            if windows.isEmpty { Text("暂无可用额度信息") }
            if session.usage.stale == true || !session.online { Text("上次读取的结果").foregroundStyle(.secondary) }
            if session.demo { Text("仅展示模拟数据").foregroundStyle(.secondary) }
        }.navigationTitle("剩余额度").task { await session.refreshUsage() }.refreshable {
            await session.refreshUsage()
        }
    }
}

private struct CreateChat: View {
    let session: Workspace
    @State private var base = ""
    @State private var name = ""
    var body: some View {
        Form {
            Section("沿用已有聊天的项目目录") {
                Picker("项目来源", selection: $base) {
                    ForEach(session.catalog.threads) { row in
                        Text((row.groupName ?? "聊天") + " / " + row.name).tag(row.id)
                    }
                }.pickerStyle(.navigationLink)
                TextField("标题（可选）", text: $name)
            }
            Button {
                Task { await session.create(base: base, name: name) }
            } label: {
                Label("创建聊天", systemImage: "square.and.pencil").font(.headline).frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent).controlSize(.large)
            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            .disabled(!session.available || base.isEmpty || name.count > 80)
        }.navigationTitle("新建聊天").onAppear {
            if base.isEmpty { base = session.selected ?? session.catalog.threads.first?.id ?? "" }
        }
    }
}

private struct Commands: View {
    @Bindable var session: Workspace
    @State private var list: CommandList?
    @State private var query = ""
    @State private var compact = false
    private var fallback: CommandList {
        let items = [
            ("new", "新建聊天"), ("model", "选择模型"), ("status", "聊天状态"), ("usage", "查看用量"), ("queue", "排队消息"),
            ("search", "定位对话"), ("settings", "设置"), ("sync", "重新同步"),
        ]
        return CommandList(
            commands: items.map { .init(name: $0.0, action: $0.0, description: $0.1) },
            skills: session.demo ? [.init(id: "review", name: "review", description: "检查代码并汇总建议")] : [])
    }
    var body: some View {
        List {
            if let list {
                Section("命令") {
                    ForEach(list.commands, id: \.name) { item in
                        if matches(item.name, item.description), item.action != "skills", item.action != "help",
                            item.action != "new" || session.catalog.canCreateThreads == true,
                            item.action != "compact" || session.permissions.compact
                        {
                            Button {
                                run(item.action)
                            } label: {
                                LabeledContent {
                                    Text("/" + item.name).font(.subheadline.monospaced())
                                } label: {
                                    Label(item.description, systemImage: symbol(for: item.action))
                                }
                            }
                        }
                    }
                }
                if let skills = list.skills, !skills.isEmpty {
                    Section("电脑技能") {
                        ForEach(skills.filter { matches($0.name, $0.description ?? "") }) { skill in
                            Button {
                                session.draft.skill = skill
                                clearSlash()
                                session.panel = nil
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("/" + skill.name)
                                    Text(skill.description ?? "").font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            } else {
                ProgressView()
            }
        }.searchable(text: $query, prompt: "搜索命令与技能")
            .navigationTitle("命令与技能")
            .confirmationDialog("在电脑上压缩当前上下文？", isPresented: $compact, titleVisibility: .visible) {
                Button("压缩") {
                    if let id = session.selected {
                        Task { await session.run(Command(threadId: id, op: "compact")) }
                    }
                }
            }
            .task {
                var result = fallback
                if session.online, let api = session.api, let id = session.selected {
                    do { result = try await api.get("commands", ["threadId": id]) } catch { session.error(error) }
                }
                guard !Task.isCancelled else { return }
                list = result
                let raw = session.draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.hasPrefix("/"), let item = result.commands.first(where: { "/" + $0.name == raw }) {
                    run(item.action)
                } else if raw == "/" {
                    clearSlash()
                }
            }
    }
    private func symbol(for action: String) -> String {
        switch action {
        case "new": "square.and.pencil"
        case "model": "cpu"
        case "status": "info.circle"
        case "usage": "gauge.with.dots.needle.33percent"
        case "queue": "text.badge.plus"
        case "search": "magnifyingglass"
        case "settings": "gearshape"
        case "sync": "arrow.clockwise"
        case "compact": "arrow.down.right.and.arrow.up.left"
        default: "command"
        }
    }
    func matches(_ name: String, _ description: String) -> Bool {
        query.isEmpty || (name + description).localizedCaseInsensitiveContains(query)
    }
    func clearSlash() { if session.draft.text.wholeMatch(of: /\/[a-zA-Z]*\s*/) != nil { session.draft.text = "" } }
    func run(_ action: String) {
        clearSlash()
        switch action {
        case "sync":
            session.restart()
            session.panel = nil
        case "queue": session.panel = .controls
        case "model": session.panel = .models
        case "new": if session.catalog.canCreateThreads == true { session.panel = .create }
        case "compact": if session.permissions.compact { compact = true }
        case "status", "settings", "usage", "search": session.panel = Panel(rawValue: action)
        default: break
        }
    }
}

private struct ModelPicker: View {
    let session: Workspace
    @State var list: ModelList?
    @State var model = ""
    @State var effort = ""
    @State var tier = "default"
    var selected: ModelList.Model? { list?.models.first { $0.model == model } }
    var next: Bool { ["nextTurn", "draft"].contains(list?.modelSelectionMode) }
    var speed: Bool { !next && selected?.serviceTiers?.contains(where: { $0.id == "priority" }) == true }
    var body: some View {
        Form {
            if let list {
                if list.modelSelectionMode == "window" {
                    Text("桌面窗口使用 Mac 的模型和思考强度，请在电脑端更改。")
                } else if list.models.isEmpty {
                    Text("没有可用模型")
                } else {
                    Section {
                        Picker("模型", selection: $model) {
                            ForEach(list.models, id: \.model) { Text($0.displayName ?? $0.model).tag($0.model) }
                        }
                        Picker("思考强度", selection: $effort) {
                            ForEach(selected?.efforts ?? [], id: \.self) { Text($0).tag($0) }
                        }
                        if speed {
                            Picker("速度", selection: $tier) {
                                Text("标准").tag("default")
                                Text("快速").tag("priority")
                            }
                        }
                    } footer: {
                        Text(next ? "只用于下一条新任务。插话和排队不会改变模型。" : "更改将应用到电脑上的聊天设置。")
                    }
                    Button(next ? "保存到草稿" : "应用", systemImage: next ? "square.and.pencil" : "checkmark") {
                        if next {
                            session.draft.next = .init(model: model, effort: effort)
                            session.panel = nil
                        } else if let id = session.selected {
                            Task {
                                await session.run(
                                    Command(
                                        threadId: id, op: "model", model: model, effort: effort,
                                        serviceTier: speed ? tier : nil))
                            }
                        }
                    }.disabled(model.isEmpty || effort.isEmpty || session.busy)
                }
            } else {
                ProgressView()
            }
            Button("跟随电脑设置", systemImage: "desktopcomputer") {
                session.draft.next = nil
                session.panel = nil
            }
        }.navigationTitle("模型与思考强度")
            .onChange(of: model) { _, _ in
                if selected?.efforts?.contains(effort) != true {
                    effort = selected?.defaultEffort ?? selected?.efforts?.first ?? ""
                }
            }
            .task {
                do {
                    var data = ModelList(
                        models: [
                            .init(model: "演示模型", defaultEffort: "medium", efforts: ["low", "medium", "high"])
                        ], modelSelectionMode: "nextTurn")
                    if let api = session.api, let id = session.selected {
                        data = try await api.get("models", ["threadId": id])
                    }
                    let current = session.draft.next ?? data.current
                    list = data
                    model =
                        data.models.first(where: { $0.model == current?.model })?.model ?? data.models.first?.model
                        ?? ""
                    effort = current?.effort ?? selected?.defaultEffort ?? ""
                    tier = current?.serviceTier ?? "default"
                } catch {
                    list = ModelList(models: [])
                    session.error(error)
                }
            }
    }
}

private struct ProjectFiles: View {
    let session: Workspace
    var path = ""
    @State private var dir: Directory?
    @State private var query = ""
    var body: some View {
        List {
            if let dir {
                ForEach(
                    dir.rows.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) },
                    id: \.name
                ) { entry in
                    let name = path.isEmpty ? entry.name : path + "/" + entry.name
                    if entry.dir {
                        NavigationLink {
                            ProjectFiles(session: session, path: name)
                        } label: {
                            Label(entry.name, systemImage: "folder")
                        }
                    } else {
                        Button {
                            let quoted = name.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "\\" })
                            let encoder = JSONEncoder()
                            encoder.outputFormatting = .withoutEscapingSlashes
                            let value =
                                quoted
                                ? (try? encoder.encode(name)).map { String(decoding: $0, as: UTF8.self) } ?? name
                                : name
                            session.draft.text += "@" + value + " "
                            session.panel = nil
                        } label: {
                            Label(entry.name, systemImage: "doc")
                        }
                    }
                }
                if dir.truncated == true { Text("只显示前 1,000 项") }
            } else {
                ProgressView()
            }
        }.navigationTitle(path.isEmpty ? "引用项目文件" : path).searchable(text: $query, prompt: "筛选当前目录")
            .task {
                do {
                    if let api = session.api, let id = session.selected {
                        dir = try await api.get("project-files", ["threadId": id, "dir": path])
                    } else if session.demo {
                        dir = Directory(
                            rows: path.isEmpty
                                ? [.init(name: "Sources", dir: true), .init(name: "README.md", dir: false)]
                                : [.init(name: "Reader.swift", dir: false)])
                    }
                } catch {
                    dir = Directory(rows: [])
                    session.error(error)
                }
            }
    }
}
