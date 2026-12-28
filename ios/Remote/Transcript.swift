import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct Conversation: View {
    @Bindable var session: Workspace
    @State private var follow = true
    @State private var browsing = false
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var searching = false
    @State private var preview: URL?
    @State private var files: [String: URL] = [:]
    @AppStorage("font") private var font = 17
    @ScaledMetric(relativeTo: .body) var base = 17.0
    // Tool activity updates the counter without changing the reading position.
    private struct Tail: Equatable {
        let id, message, status, failure, reply: String?
    }
    private var tail: Tail {
        let last = session.turns.last
        let message = last?.timeline?.last(where: { $0.type == "message" || $0.type == "user" })?.text
        return Tail(
            id: last?.id, message: message ?? last?.agentMessages?.last,
            status: last?.status, failure: last?.failureReason, reply: session.thread?.reply)
    }
    var visible: [Turn] {
        if query.isEmpty { return session.turns }
        return session.turns.filter { turn in
            turn.events.contains { event in
                [event.text, event.input, event.output, event.title].compactMap { $0 }.joined()
                    .localizedCaseInsensitiveContains(query)
            }
        }
    }
    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(visible) { turn in
                        TurnView(turn: turn, session: session, files: $files, preview: $preview)
                    }
                    if query.isEmpty {
                        if let reply = session.thread?.reply, session.online {
                            Text(reply).lineSpacing(4).textSelection(.enabled)
                        } else if let progress = session.turns.last?.latestProgress {
                            RichMessage(text: progress)
                        }
                        if let thread = session.thread, session.online, thread.working,
                            thread.live || thread.windowBusy == true
                        {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text(
                                    thread.waiting
                                        ? "等待输入"
                                        : thread.activity?.summary ?? thread.recordedActivity?.summary ?? "正在执行…")
                                if let ms = session.turns.last?.startedAtMs,
                                    session.turns.last?.status == "inProgress"
                                {
                                    Text(Date(timeIntervalSince1970: ms / 1000), style: .timer).monospacedDigit()
                                }
                            }.font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.system(size: base * Double(font) / 17))
                .frame(maxWidth: 780, alignment: .leading).frame(maxWidth: .infinity).padding(.horizontal, 18)
                .padding(.top)
                Color.clear.frame(height: 12).id("end")
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            // Do not scroll in response to the lazy stack refining its height
            // estimate as older rows come into view.
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting || phase == .decelerating {
                    browsing = true
                } else if phase == .idle {
                    let g = context.geometry
                    let remaining = g.contentSize.height - g.visibleRect.maxY
                    if browsing || remaining < 44 || g.visibleRect.minY < 1 {
                        follow = remaining < 44
                    }
                    browsing = false
                }
            }
            .onChange(of: tail) { old, _ in
                if !browsing && !searching && (follow || old.id == nil) {
                    follow = true
                    scroll.scrollTo("end", anchor: .bottom)
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { g in
                g.containerSize.height - g.contentInsets.bottom
            } action: { _, _ in
                if follow && !searching && !browsing { scroll.scrollTo("end", anchor: .bottom) }
            }
            .scrollDismissesKeyboard(.interactively)
            .overlay {
                if visible.isEmpty && session.thread?.working != true {
                    if !query.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else if session.thread == nil {
                        if session.online || session.opening {
                            ProgressView("正在同步聊天…")
                        } else {
                            Text(session.status).foregroundStyle(.secondary).padding()
                        }
                    } else {
                        ContentUnavailableView("开始新对话", systemImage: "text.bubble")
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if !follow && !searching {
                    Button("回到最新", systemImage: "arrow.down") {
                        browsing = false
                        follow = true
                        withAnimation(reduceMotion ? nil : .snappy) { scroll.scrollTo("end", anchor: .bottom) }
                    }
                    .labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                    .padding(.bottom, 8)
                }
            }
            .safeAreaBar(edge: .top) {
                if searching {
                    HStack {
                        TextField("查找聊天内容", text: $query).textFieldStyle(.roundedBorder)
                            .focused($searchFocused).onAppear { searchFocused = true }
                        Button("完成") {
                            searching = false
                            query = ""
                            if follow { scroll.scrollTo("end", anchor: .bottom) }
                        }
                    }.padding(.horizontal)
                }
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                Composer(session: session).frame(maxWidth: 800)
                    .frame(maxWidth: .infinity)
                    .background {
                        let surface = Color(uiColor: .systemBackground)
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: surface.opacity(0.93), location: 0.18),
                                .init(color: surface, location: 0.72),
                            ], startPoint: .top, endPoint: .bottom
                        )
                        .padding(.top, -16).ignoresSafeArea(edges: .bottom)
                    }
            }
        }
        .navigationTitle(session.row?.name ?? "聊天").navigationBarTitleDisplayMode(.inline)
        .navigationSubtitle(session.subtitle)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("聊天状态", systemImage: "info.circle") { session.panel = .status }
                    Button("查找聊天内容", systemImage: "magnifyingglass") {
                        searching.toggle()
                        query = ""
                    }
                    Button("账户用量", systemImage: "gauge.with.dots.needle.33percent") { session.panel = .usage }
                    Button("重新同步", systemImage: "arrow.clockwise") { session.restart() }
                    Button("设置", systemImage: "gearshape") { session.panel = .settings }
                    Button("切换电脑", systemImage: "desktopcomputer") { session.panel = .devices }
                } label: {
                    Label("聊天菜单", systemImage: "ellipsis")
                }
                .disabled(session.busy)
            }
        }
        .quickLookPreview($preview, in: Array(files.values))
        .environment(
            \.openURL,
            OpenURLAction { url in
                ["http", "https"].contains(url.scheme?.lowercased()) ? .systemAction : .discarded
            })
    }
}

private struct TurnView: View {
    let turn: Turn
    let session: Workspace
    @Binding var files: [String: URL]
    @Binding var preview: URL?
    private var groups: [[Event]] {
        var result: [[Event]] = []
        for e in turn.events {
            if e.isWork && result.last?.first?.isWork == true {
                result[result.count - 1].append(e)
            } else {
                result.append([e])
            }
        }
        return result
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                if let first = group.first {
                    if first.isWork {
                        WorkLog(events: group, duration: turn.durationMs) { row in
                            event(row)
                        }
                    } else {
                        event(first)
                    }
                }
            }
            if let failure = turn.failureReason { Text(failure).foregroundStyle(.red) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    func event(_ row: Event) -> some View {
        let user = row.type == "user"
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(row.quotes ?? [], id: \.self) { quote in Text(quote).font(.callout).foregroundStyle(.secondary)
            }
            if row.type == "tool" {
                let details = (row.commands ?? [row]).compactMap { cmd -> String? in
                    let value = [
                        cmd.input, cmd.output, cmd.exitCode.map { "退出码 \($0)" },
                        cmd.truncated == true ? "… 已截断" : nil,
                    ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
                    return value.isEmpty ? nil : value
                }
                let title = [
                    row.agentName, row.activityLabel ?? row.title, row.actionLabel,
                    row.status == "inProgress" ? "执行中" : nil,
                ].compactMap { $0 }.joined(separator: " · ")
                if details.isEmpty {
                    Label(title.isEmpty ? "工具操作" : title, systemImage: "wrench.and.screwdriver")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    DisclosureGroup {
                        ForEach(Array(details.enumerated()), id: \.offset) { _, detail in
                            CodeBlock(value: detail)
                        }
                    } label: {
                        Label(title.isEmpty ? "执行命令" : title, systemImage: "terminal")
                            .font(.subheadline).frame(minHeight: 44)
                    }
                }
            } else if let text = row.text, !text.isEmpty {
                if user {
                    Text(display(text, row).trimmingCharacters(in: .newlines))
                        .lineSpacing(3).textSelection(.enabled).padding(.horizontal, 14).padding(.vertical, 10)
                        .background(.indigo.opacity(0.12), in: .rect(cornerRadius: 21))
                } else {
                    RichMessage(text: text)
                }
            }
            ForEach(row.files ?? []) { file in
                FileLink(file: file, session: session, files: $files, preview: $preview)
            }
        }.padding(user ? .leading : .trailing, user ? 34 : 0)
            .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
            .contextMenu {
                if let text = row.text {
                    Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
                    ShareLink(item: text)
                }
            }
    }
    func display(_ text: String, _ row: Event) -> String {
        if row.files?.isEmpty == false, text.hasPrefix("# Files mentioned by the user:"),
            let range = text.range(of: "## My request:")
        {
            return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.hasPrefix("<send_user_message_question_reply>") {
            let json = text.replacingOccurrences(of: "<send_user_message_question_reply>", with: "")
                .replacingOccurrences(of: "</send_user_message_question_reply>", with: "")
            struct Answer: Decodable { let question, answer: String }
            let decoder = JSONDecoder()
            let data = Data(json.utf8)
            if let items = (try? decoder.decode([Answer].self, from: data))
                ?? (try? decoder.decode(Answer.self, from: data)).map({ [$0] })
            {
                return items.map { $0.question + "\n" + $0.answer }.joined(separator: "\n")
            }
        }
        return text
    }
}

private struct WorkLog<Content: View>: View {
    let events: [Event]
    let duration: Double?
    let render: (Event) -> Content
    @State private var presented = false

    var body: some View {
        Button {
            presented = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.left.forwardslash.chevron.right").foregroundStyle(.tint)
                Text("工作过程").fontWeight(.medium)
                let count = events.filter { $0.type == "tool" }.count
                if count > 0 { Text("\(count) 项操作").monospacedDigit() }
                Spacer(minLength: 0)
                if let duration, duration >= 0 {
                    let seconds = Int(duration / 1000)
                    Text(seconds < 60 ? "\(seconds) 秒" : "\(seconds / 60) 分 \(seconds % 60) 秒")
                        .monospacedDigit()
                }
                Image(systemName: "chevron.right").font(.caption.bold())
            }
            .font(.footnote).foregroundStyle(.secondary)
            .padding(.horizontal, 12).frame(minHeight: 44)
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 15))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("工作过程")
        .accessibilityValue("\(events.count) 条记录")
        .sheet(isPresented: $presented) {
            NavigationStack {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(WorkRow.grouped(events)) { item in
                            let row = item.event
                            if item.count > 1 {
                                HStack {
                                    render(row)
                                    Text("\(item.count) 次").font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.secondary).fixedSize()
                                }
                            } else if row.type == "message", row.text?.hasPrefix("::browser-complete{") == true {
                                Label("已完成界面操作", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                            } else {
                                render(row)
                            }
                            Divider()
                        }
                    }.padding()
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .alignment)
                .navigationTitle("工作过程").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成", systemImage: "checkmark") { presented = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }
}

struct CodeBlock: View {
    var value: String
    var language = ""
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(language).foregroundStyle(.secondary)
                Spacer()
                Button("复制代码", systemImage: "doc.on.doc") { UIPasteboard.general.string = value }
            }.font(.caption)
            ScrollView(.horizontal) {
                Text(value).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            }
        }.padding(12).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 13))
    }
}

private struct RichMessage: View {
    var text: String
    private struct Block: Identifiable {
        let id: Int
        var text: String
        var language: String?
    }
    private var blocks: [Block] {
        var result: [Block] = []
        var lines: [String] = []
        var lang: String?
        func flush() {
            if !lines.isEmpty {
                result.append(Block(id: result.count, text: lines.joined(separator: "\n"), language: lang))
                lines = []
            }
        }
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                flush()
                lang = lang == nil ? String(line.dropFirst(3)) : nil
            } else if lang != nil {
                lines.append(line)
            } else if line.isEmpty {
                flush()
            } else if line.hasPrefix("#") {
                flush()
                lines = [line]
                flush()
            } else {
                lines.append(line.replacingOccurrences(of: "^[-*] ", with: "• ", options: .regularExpression))
            }
        }
        flush()
        return result
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                if let lang = block.language {
                    CodeBlock(value: block.text, language: lang)
                } else {
                    let heading = block.text.prefix(while: { $0 == "#" }).count
                    let raw =
                        heading > 0 && block.text.dropFirst(heading).first == " "
                        ? String(block.text.dropFirst(heading + 1)) : block.text
                    let formatted = try? AttributedString(
                        markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                    Text(formatted ?? AttributedString(raw)).font(heading > 0 ? .headline : nil).lineSpacing(4)
                        .textSelection(.enabled)
                }
            }
        }
    }
}

private struct FileLink: View {
    let file: RemoteFile
    let session: Workspace
    @Binding var files: [String: URL]
    @Binding var preview: URL?
    @State private var textPreview: String?
    @State private var image: UIImage?
    @State private var busy = false
    var body: some View {
        VStack(alignment: .leading) {
            Button {
                Task { await load(open: true) }
            } label: {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 240).clipShape(
                        .rect(cornerRadius: 16))
                } else {
                    Label(file.name, systemImage: "doc").lineLimit(2)
                }
            }.disabled(busy || !session.online)
            if let url = files[file.id] {
                ShareLink(item: url) { Label("分享或存储到文件", systemImage: "square.and.arrow.up").font(.caption) }
            }
            if busy { ProgressView() }
        }.sheet(isPresented: Binding(get: { textPreview != nil }, set: { if !$0 { textPreview = nil } })) {
            NavigationStack {
                ScrollView {
                    if ["md", "markdown"].contains((file.name as NSString).pathExtension.lowercased()) {
                        RichMessage(text: textPreview ?? "").padding()
                    } else {
                        Text(textPreview ?? "").font(.system(.callout, design: .monospaced)).textSelection(
                            .enabled
                        )
                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                    }
                }.navigationTitle(file.name).navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if let url = files[file.id] { ShareLink(item: url) }
                        Button("完成") { textPreview = nil }
                    }
            }
        }.task(id: session.online) { if file.kind == "image" && session.online { await load(open: false) } }
    }
    func load(open: Bool) async {
        guard let api = session.api, let id = session.selected else { return }
        busy = true
        defer { busy = false }
        do {
            let url: URL
            if let local = files[file.id] {
                url = local
            } else {
                let data = try await api.download(file, from: id)
                try Task.checkCancellation()
                guard id == session.selected, !session.closed, !session.locked else { return }
                url = try Attachment.stage(data, name: file.name).url
                files[file.id] = url
            }
            if file.kind == "image" {
                image = await UIImage(contentsOfFile: url.path)?.byPreparingThumbnail(
                    ofSize: CGSize(width: 700, height: 700))
            }
            if open {
                if file.kind == "text", let bytes = try? Data(contentsOf: url, options: .mappedIfSafe),
                    bytes.count <= 2 * 1024 * 1024,
                    let source = String(data: bytes, encoding: .utf8)
                {
                    textPreview = source
                } else if QLPreviewController.canPreview(url as NSURL) {
                    preview = url
                } else {
                    session.notice = "此格式请通过分享按钮打开"
                }
            }
        } catch { if open { session.error(error) } }
    }
}
