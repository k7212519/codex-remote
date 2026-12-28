import Network
import SwiftUI
import UserNotifications

final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions
    { [.banner, .sound] }
}

@main struct RemoteApp: App {
    @State private var library = Library()
    @Environment(\.scenePhase) private var phase
    @AppStorage("theme") private var theme = "system"
    @AppStorage("city") private var city = "北京"
    private let notifications = NotificationDelegate()
    init() { UNUserNotificationCenter.current().delegate = notifications }
    var body: some Scene {
        WindowGroup {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Group {
                    if let session = library.current {
                        WorkspaceView(session: session).id(session.computer.id)
                    } else {
                        Welcome(library: library)
                    }
                }
                .preferredColorScheme(Appearance.scheme(theme, city: city, at: context.date))
                .tint(.indigo)
                .alert(
                    "连接提示",
                    isPresented: Binding(
                        get: { library.problem != nil }, set: { if !$0 { library.problem = nil } })
                ) {
                    Button("好") {}
                } message: {
                    Text(library.problem ?? "")
                }
                .privacySensitive()
                .overlay {
                    if phase == .background {
                        Color(uiColor: .systemBackground).ignoresSafeArea().overlay(
                            Image(systemName: "lock.fill").font(.largeTitle))
                    }
                }
            }
        }
    }
}

struct WorkspaceView: View {
    @Bindable var session: Workspace
    @Environment(\.scenePhase) var phase
    @State var password = ""
    var body: some View {
        Group {
            if session.locked {
                NavigationStack {
                    Form {
                        Section(session.computer.name) {
                            SecureField("Mac 访问密码", text: $password).textContentType(.password)
                            Button("解锁", systemImage: "lock.open") {
                                let value = password
                                password = ""
                                Task { await session.unlock(value) }
                            }.disabled(password.isEmpty || session.busy)
                        }
                        Button("返回电脑列表", systemImage: "desktopcomputer") { session.library.leave() }
                    }.navigationTitle("解锁访问")
                }
            } else {
                NavigationSplitView(preferredCompactColumn: $session.column) {
                    ChatList(session: session)
                } detail: {
                    if let id = session.selected {
                        Conversation(session: session).id(id)
                    } else {
                        ContentUnavailableView(
                            "选择聊天", systemImage: "bubble.left.and.bubble.right", description: Text("从侧边栏打开已授权的会话。")
                        )
                    }
                }
                .sheet(item: $session.panel) { panel in
                    NavigationStack {
                        PanelView(session: session, panel: panel)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("关闭", systemImage: "xmark") { session.panel = nil }
                                }
                            }
                            .navigationBarTitleDisplayMode(.inline)
                    }.interactiveDismissDisabled(session.busy)
                        .modifier(TransferConsent(session: session, insideSheet: true))
                        .alert("操作提示", isPresented: problemBinding) {
                            Button("好") {}
                        } message: {
                            Text(session.problem ?? "")
                        }
                }
            }
        }
        .modifier(TransferConsent(session: session, insideSheet: false))
        .task(id: session.revision) { if phase != .background { await session.synchronize() } }
        .task(id: phase) {
            guard phase == .active, !session.demo else { return }
            let monitor = NWPathMonitor()
            defer { monitor.cancel() }
            for await path in monitor {
                guard !Task.isCancelled else { return }
                if path.status == .satisfied, session.retryAt != nil, !session.busy, !session.locked {
                    session.restart()
                }
            }
        }
        .onChange(of: phase) { old, new in
            guard !session.demo else { return }
            if new == .background || old == .background && new == .active {
                session.restart()
            } else if new == .active && !session.online {
                session.restart()
            }
        }
        .alert(
            "操作提示",
            isPresented: Binding(
                get: { session.problem != nil && session.panel == nil }, set: { if !$0 { session.problem = nil } })
        ) {
            Button("好") {}
        } message: {
            Text(session.problem ?? "")
        }
        .overlay(alignment: .top) {
            if let text = session.notice {
                Text(text).font(.subheadline).padding().glassEffect().padding(.top, 58)
                    .task(id: text) {
                        try? await Task.sleep(for: .seconds(3))
                        if !Task.isCancelled { session.notice = nil }
                    }
                    .onTapGesture { session.notice = nil }
            }
        }
    }
    private var problemBinding: Binding<Bool> {
        Binding(get: { session.problem != nil }, set: { if !$0 { session.problem = nil } })
    }
}

struct ChatList: View {
    @Bindable var session: Workspace
    var filtered: [Chat] {
        session.catalog.threads.filter {
            session.search.isEmpty
                || ($0.name + " " + ($0.groupName ?? "")).localizedCaseInsensitiveContains(session.search)
        }
    }
    var body: some View {
        List {
            if !session.online {
                Button {
                    session.restart()
                } label: {
                    Label(session.status, systemImage: "arrow.clockwise").font(.subheadline)
                }
            }
            let groups = Dictionary(grouping: filtered, by: { $0.groupId ?? "other" })
            let keys = filtered.reduce(into: [String]()) {
                if !$0.contains($1.groupId ?? "other") { $0.append($1.groupId ?? "other") }
            }
            ForEach(keys, id: \.self) { key in
                let rows = groups[key] ?? []
                Section {
                    ForEach(rows) { row in
                        Button {
                            session.choose(row.id)
                        } label: {
                            HStack(spacing: 12) {
                                let state =
                                    session.demo
                                    ? session.demoStates[row.id]
                                    : session.selected == row.id ? session.thread : nil
                                Image(
                                    systemName: state?.waiting == true
                                        ? "questionmark.bubble.fill"
                                        : state?.working == true ? "waveform" : "bubble.left"
                                )
                                .foregroundStyle(state?.waiting == true ? Color.orange : .indigo)
                                .frame(width: 24)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(row.name).foregroundStyle(.primary).lineLimit(2)
                                    if let draft = session.drafts[row.id], !draft.empty {
                                        Text("草稿  \(draft.text)").lineLimit(1).foregroundStyle(.orange).font(
                                            .caption)
                                    } else if let date = row.updatedAt {
                                        Text(
                                            Date(timeIntervalSince1970: date > 1e11 ? date / 1000 : date),
                                            style: .relative
                                        ).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                    .foregroundStyle(
                                        .tertiary)
                            }.contentShape(Rectangle()).padding(.vertical, 5)
                        }.buttonStyle(.plain).disabled(session.busy)
                            .contextMenu {
                                Button("在手机上查看", systemImage: "iphone") { session.choose(row.id, open: false) }
                                Button("同时在 Mac 打开", systemImage: "desktopcomputer") { session.choose(row.id) }
                            }
                    }
                } header: {
                    Label(rows.first?.groupName ?? "聊天", systemImage: key == "pinned" ? "pin.fill" : "folder")
                }
            }
        }
        .overlay {
            if filtered.isEmpty && session.online {
                if !session.search.isEmpty {
                    ContentUnavailableView.search(text: session.search)
                } else {
                    ContentUnavailableView(
                        "暂无授权聊天", systemImage: "bubble.left", description: Text("请在 Mac 上选择允许访问的聊天。"))
                }
            }
        }
        .navigationTitle("聊天")
        .navigationSubtitle(session.computer.name)
        .searchable(text: $session.search, prompt: "搜索聊天或项目")
        .refreshable { session.restart() }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("切换电脑", systemImage: "desktopcomputer") { session.panel = .devices }.disabled(session.busy)
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("设置", systemImage: "gearshape") { session.panel = .settings }
                Button("新建聊天", systemImage: "square.and.pencil") { session.panel = .create }
                    .disabled(
                        !session.available || session.catalog.canCreateThreads != true
                            || session.catalog.threads.isEmpty)
            }
        }
    }
}

private struct TransferConsent: ViewModifier {
    let session: Workspace
    let insideSheet: Bool
    func body(content: Content) -> some View {
        let shown = Binding(
            get: { session.transfer != nil && (session.panel != nil) == insideSheet },
            set: { if !$0 { session.transfer = nil } })
        content.alert("允许共享本次连接的内容？", isPresented: shown, presenting: session.transfer) { cmd in
            Button("同意并发送") {
                session.consent = true
                Task { await session.run(cmd, sending: cmd.op != "answer") }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text(
                "你发送的消息、附件、项目引用和回答会传给「\(session.computer.name)」上的 Codex，并可能由 OpenAI 或该 Mac 配置的第三方 AI 服务处理。请先确认服务提供方和数据权限。可随时在设置中撤回。"
            )
        }
    }
}
