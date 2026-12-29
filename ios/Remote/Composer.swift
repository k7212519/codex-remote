import PhotosUI
import SwiftUI

struct Composer: View {
    @Bindable var session: Workspace
    @State private var importing = false
    @State private var photos = false
    @State private var items: [PhotosPickerItem] = []
    @State private var pending: Command?
    @State private var staging = false
    @FocusState private var focused: Bool
    @State private var softwareKeyboard = false
    private var showDismiss: Bool { focused || softwareKeyboard }
    @Environment(\.verticalSizeClass) private var heightClass
    var body: some View {
        let t = session.thread
        VStack(spacing: 7) {
            if session.online, let t, t.waiting || !(t.queuedMessages ?? []).isEmpty {
                Button {
                    session.panel = .controls
                } label: {
                    HStack {
                        Label(
                            t.waiting ? "等待处理" : "排队消息 · \(t.queuedMessages?.count ?? 0)",
                            systemImage: t.waiting
                                ? "questionmark.bubble.fill" : "text.line.first.and.arrowtriangle.forward")
                        Spacer()
                        Image(systemName: "chevron.up")
                    }.font(.subheadline.weight(.medium)).padding(.horizontal, 6)
                }.buttonStyle(.glass).controlSize(.large)
            }
            if let retry = session.retryAt {
                Button {
                    session.restart()
                } label: {
                    TimelineView(.periodic(from: .now, by: 1)) { tick in
                        let seconds = max(1, Int(ceil(retry.timeIntervalSince(tick.date))))
                        Label("连接中断 · \(seconds) 秒后重试 · 立即连接", systemImage: "arrow.clockwise")
                            .font(.footnote.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                .buttonStyle(.glass)
            } else if let hint {
                Button(hint, systemImage: "info.circle") { session.panel = .status }
                    .font(.footnote).foregroundStyle(.secondary).lineLimit(2).padding(.vertical, 4)
            }
            VStack(spacing: 0) {
                extras
                HStack(alignment: .bottom, spacing: 0) {
                    TextField("给 Codex 发消息", text: $session.draft.text, axis: .vertical)
                        .accessibilityIdentifier("draft").lineLimit(1...(heightClass == .compact ? 2 : 6)).focused(
                            $focused
                        )
                        .padding(.leading, 14).padding(.trailing, showDismiss ? 0 : 14).frame(minHeight: 44)
                        .onChange(of: session.draft.text) { _, text in
                            if text == "/" { session.panel = .commands }
                        }
                    if showDismiss {
                        tool("收起键盘", "keyboard.chevron.compact.down") {
                            if focused {
                                focused = false
                            } else {
                                UIApplication.shared.sendAction(
                                    #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 0) {
                    Menu {
                        PasteButton(supportedContentTypes: [.image, .fileURL], payloadAction: receive)
                        Button("选择照片", systemImage: "photo.on.rectangle") { photos = true }
                        Button("浏览文件", systemImage: "folder") { importing = true }
                        Button("引用项目文件", systemImage: "at") { session.panel = .project }
                            .disabled(t?.projectFiles != true || !session.online)
                    } label: {
                        Image(systemName: "plus").fontWeight(.medium)
                            .frame(width: 32, height: 32).background(.quaternary, in: Circle())
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("添加附件")
                    tool("命令与技能", "command") { session.panel = .commands }
                    let model = session.draft.next?.model ?? t?.model ?? "模型"
                    Button {
                        session.panel = .models
                    } label: {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 5) {
                                Text(model).font(.subheadline.weight(.medium))
                                Image(systemName: "chevron.down").font(.caption2.bold())
                            }.fixedSize().padding(.horizontal, 10)
                            Image(systemName: "cpu").frame(width: 38)
                        }
                        .frame(minHeight: 32).background(.tint.opacity(0.09), in: Capsule())
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.accessibilityLabel("选择模型").accessibilityValue(model)
                    Spacer(minLength: 0)
                    if staging || session.busy {
                        ProgressView().padding(.trailing, 14)
                    } else {
                        tool("听写", "mic") { session.panel = .voice }
                        if session.permissions.queue {
                            tool("排队", "text.badge.plus") { submit(true) }
                                .disabled(session.message(true) == nil)
                        }
                        if let stop = session.stopCommand {
                            tool("停止任务", "stop.circle.fill") { pending = stop }.font(.title2).tint(.red)
                        }
                        let followUp = session.permissions.send == "window-follow-up"
                        let mode = session.permissions.send == "steer" ? "插话" : followUp ? "跟进" : "发送"
                        Button {
                            submit(false)
                        } label: {
                            if mode != "发送" {
                                Text(mode).font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.75)
                            } else {
                                Image(systemName: "arrow.up").font(.body.bold()).frame(width: 24, height: 24)
                            }
                        }.buttonStyle(.glassProminent)
                            .buttonBorderShape(mode == "发送" ? .circle : .capsule)
                            .frame(minWidth: 44, minHeight: 44).accessibilityLabel(mode)
                            .keyboardShortcut(
                                .return, modifiers: .command
                            )
                            .disabled(session.message() == nil)
                    }
                }
            }.padding(8).glassEffect(.regular, in: .rect(cornerRadius: 28))
                .disabled(session.busy || staging)
        }.padding(.horizontal, 12).padding(.bottom, 5)
            // iOS 26 can lose the focus binding when a vertical TextField grows
            // into a scrolling editor, even while its keyboard remains visible.
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                if #unavailable(iOS 27) { softwareKeyboard = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                softwareKeyboard = false
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: true) {
                result in
                let id = session.selected
                Task {
                    staging = true
                    defer { staging = false }
                    do {
                        for url in try result.get() {
                            guard session.draft.files.count < 8 else { throw Failure("每条消息最多 8 个文件。") }
                            session.attach(try await Attachment.copy(url), to: id)
                        }
                    } catch { session.error(error) }
                }
            }
            .photosPicker(
                isPresented: $photos, selection: $items, maxSelectionCount: max(1, 8 - session.draft.files.count),
                matching: .images, preferredItemEncoding: .current
            )
            .onChange(of: items) { _, photos in
                guard !photos.isEmpty else { return }
                let id = session.selected
                Task {
                    staging = true
                    defer {
                        items = []
                        staging = false
                    }
                    do {
                        for photo in photos {
                            guard let data = try await photo.loadTransferable(type: Data.self) else {
                                throw Failure("无法读取照片")
                            }
                            session.attach(try await Attachment.photo(data), to: id)
                        }
                    } catch { session.error(error) }
                }
            }
            .onDrop(of: [UTType.fileURL.identifier, UTType.image.identifier], isTargeted: nil) { providers in
                receive(providers)
                return true
            }
            .modifier(AttachmentPaste(session: session))
            .confirmationDialog(
                pending?.op.hasSuffix("interrupt") == true
                    ? "停止 Mac 上的当前任务？"
                    : pending?.op == "window-queue"
                        ? "加入 Mac 的队列？当前任务结束后可自动执行。" : "跟进 Mac 上的任务？未找到对应按钮时，文字将留在 Mac 草稿中。",
                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                titleVisibility: .visible, presenting: pending
            ) { cmd in
                let stop = cmd.op.hasSuffix("interrupt")
                Button(stop ? "停止任务" : "确认", role: stop ? .destructive : nil) {
                    Task { await session.run(cmd, sending: !stop) }
                }
            }
    }
    private func tool(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel(title)
    }

    func receive(_ providers: [NSItemProvider]) {
        let id = session.selected
        for provider in providers.prefix(8) {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                    guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    Task { @MainActor in
                        do { session.attach(try await Attachment.copy(url), to: id) } catch {
                            session.error(error)
                        }
                    }
                }
            } else {
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        do { session.attach(try await Attachment.photo(data), to: id) } catch {
                            session.error(error)
                        }
                    }
                }
            }
        }
    }
    var hint: String? {
        if session.draft.text.utf16.count > 16000 { return "消息超过 16,000 字符，请缩短内容" }
        if !session.online { return session.status }
        if session.opening { return "正在核对 Mac 窗口" }
        if session.thread?.windowDraft == true { return "Mac 上有草稿，已暂停跟进" }
        if session.draft.next != nil && !session.permissions.model { return "请移除自选模型，跟随电脑设置" }
        if !session.draft.files.isEmpty && !session.permissions.attachments { return "此连接暂不支持附件" }
        if session.permissions.send == nil && !session.permissions.queue {
            return session.thread?.connectionNotice ?? "暂时只能编辑草稿"
        }
        return nil
    }
    @ViewBuilder var extras: some View {
        let draft = session.draft
        if draft.skill != nil || draft.next != nil || !draft.files.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    if let next = draft.next {
                        Button(next.effort ?? "跟随电脑", systemImage: "xmark") { session.draft.next = nil }
                    }
                    if let skill = draft.skill {
                        Button("/" + skill.name, systemImage: "xmark") { session.draft.skill = nil }
                    }
                    ForEach(draft.files) { file in
                        Button(file.name, systemImage: "xmark") {
                            session.draft.files.removeAll { $0.id == file.id }
                            file.remove()
                        }
                    }
                }.font(.caption).buttonStyle(.bordered)
            }
        }
    }
    func submit(_ queue: Bool) {
        let text = session.draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !queue, session.draft.skill == nil, text.wholeMatch(of: /\/[A-Za-z]+/) != nil {
            session.panel = .commands
            return
        }
        guard let cmd = session.message(queue) else { return }
        if cmd.op.hasPrefix("window-") { pending = cmd } else { Task { await session.run(cmd, sending: true) } }
    }
}

private struct PastedPhoto: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .image) { data in PastedPhoto(data: data) }
    }
}

private struct AttachmentPaste: ViewModifier {
    let session: Workspace
    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27, *) {
            content.pasteDestination(for: PastedPhoto.self) { items in
                let id = session.selected
                Task {
                    for item in items.prefix(8) {
                        do { session.attach(try await Attachment.photo(item.data), to: id) } catch {
                            session.error(error)
                        }
                    }
                }
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}
