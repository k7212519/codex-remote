import SwiftUI

struct Controls: View {
    let session: Workspace
    @State var approval: Command?
    var body: some View {
        List {
            if let t = session.thread, session.online {
                if t.live {
                    ForEach(t.attentionRequests ?? [], id: \.title) { item in
                        Label(item.title, systemImage: "desktopcomputer")
                    }
                    ForEach(t.questions ?? []) { item in
                        Questionnaire(session: session, thread: t.id, request: item)
                    }
                    ForEach(t.approvals ?? []) { item in
                        Section(item.kind == "file" ? "审批文件修改" : "审批命令") {
                            let details =
                                ([item.reason, item.cwd, item.command].compactMap { $0 }
                                + (item.changes ?? []).map { $0.path + "\n" + ($0.diff ?? "") }).joined(
                                    separator: "\n")
                            CodeBlock(value: details)
                            if session.permissions.approve && item.submitting != true {
                                ForEach(item.decisions ?? [], id: \.self) { decision in
                                    if let label = ["accept": "允许", "decline": "拒绝", "cancel": "取消"][decision] {
                                        let symbol =
                                            decision == "accept"
                                            ? "checkmark.circle"
                                            : decision == "decline" ? "xmark.circle" : "arrow.uturn.backward"
                                        Button(label, systemImage: symbol) {
                                            let cmd = Command(
                                                threadId: t.id, op: "approve", turnId: item.turnId,
                                                requestId: item.id, decision: decision)
                                            if decision == "accept" {
                                                approval = cmd
                                            } else {
                                                Task { await session.run(cmd) }
                                            }
                                        }
                                    }
                                }
                            } else {
                                Text("请在电脑上处理").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let messages = t.queuedMessages, !messages.isEmpty {
                    Section("排队消息") {
                        ForEach(messages) { message in
                            VStack(alignment: .leading) {
                                Text(message.text ?? message.prompt ?? "")
                                if session.permissions.queue && message.removable == true {
                                    Button("移出队列", systemImage: "minus.circle", role: .destructive) {
                                        Task {
                                            await session.run(
                                                Command(threadId: t.id, op: "queue-remove", messageId: message.id))
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else if !t.waiting {
                    Text("没有排队消息或待处理请求")
                }
            } else {
                Text("等待电脑连接")
            }
        }.navigationTitle("待处理与队列").disabled(session.busy)
            .confirmationDialog(
                "确认允许上述操作？", isPresented: Binding(get: { approval != nil }, set: { if !$0 { approval = nil } }),
                titleVisibility: .visible, presenting: approval
            ) { cmd in
                Button("确认允许") {
                    guard
                        session.thread?.approvals?.contains(where: {
                            $0.id == cmd.requestId && $0.turnId == cmd.turnId
                        }) == true, session.permissions.approve
                    else { return }
                    Task { await session.run(cmd) }
                }
            }
    }
}

private struct Questionnaire: View {
    let session: Workspace
    let thread: String
    let request: Prompt
    @State private var answers: [String: String] = [:]
    var body: some View {
        let fields = request.questions ?? []
        let enabled = session.permissions.answer && request.readOnly != true && request.submitting != true
        Section("等待回答") {
            ForEach(fields) { field in
                VStack(alignment: .leading, spacing: 12) {
                    Text(field.title).font(.headline)
                    ForEach(field.options ?? [], id: \.label) { choice in
                        Button {
                            answers[field.id] = choice.label
                        } label: {
                            HStack {
                                Image(
                                    systemName: answers[field.id] == choice.label
                                        ? "checkmark.circle.fill" : "circle")
                                VStack(alignment: .leading) {
                                    Text(choice.label)
                                    if let desc = choice.description, !desc.isEmpty {
                                        Text(desc).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }.buttonStyle(.borderless)
                    }
                    if field.isOther == true || field.options?.isEmpty != false {
                        let value = Binding(get: { answers[field.id] ?? "" }, set: { answers[field.id] = $0 })
                        if field.isSecret == true {
                            SecureField(field.placeholder ?? "输入回答", text: value)
                        } else {
                            TextField(field.placeholder ?? "输入回答", text: value, axis: .vertical).textFieldStyle(
                                .roundedBorder)
                        }
                    }
                }.padding(.vertical, 6).disabled(!enabled)
            }
            if enabled {
                Button("提交回答", systemImage: "paperplane") {
                    var cmd = Command(
                        threadId: thread, op: "answer", turnId: request.turnId, requestId: request.id)
                    cmd.answers = answers.mapValues {
                        .init(answers: [$0.trimmingCharacters(in: .whitespacesAndNewlines)])
                    }
                    Task { await session.run(cmd) }
                }.disabled(
                    fields.isEmpty
                        || fields.contains {
                            (answers[$0.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        })
            } else {
                Text(request.submitting == true ? "回答已提交" : "请在电脑上回答").foregroundStyle(.secondary)
            }
        }
    }
}
