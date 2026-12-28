import Foundation
import ImageIO
import UniformTypeIdentifiers

struct Attachment: Sendable, Identifiable, Equatable {
    let id = UUID()
    let url: URL
    var name: String { url.lastPathComponent }
    static let limit = 32 * 1024 * 1024
    static let root = URL.temporaryDirectory.appending(path: "RemoteFiles", directoryHint: .isDirectory)
    static func location(_ name: String) throws -> URL {
        let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        let safe = (name as NSString).lastPathComponent
        guard !["", ".", "..", "/"].contains(safe) else { throw Failure("文件名无效") }
        return folder.appending(component: safe)
    }
    static func stage(_ data: Data, name: String) throws -> Attachment {
        guard (1...limit).contains(data.count) else { throw Failure("请选择非空且不超过 32 MiB 的文件。") }
        let dest = try location(name)
        try data.write(to: dest, options: .completeFileProtection)
        return Attachment(url: dest)
    }
    // Normalize camera formats not accepted by the desktop attachment API.
    // Decode a bounded preview to avoid expanding a full 48 MP HEIC in memory.
    static func photo(_ data: Data, name: String = "photo-" + UUID().uuidString) async throws -> Attachment {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let uti = CGImageSourceGetType(source), let type = UTType(uti as String)
        else { throw Failure("无法解码照片") }
        if let ext = type.preferredFilenameExtension, ["png", "jpg", "jpeg", "gif", "webp", "bmp"].contains(ext),
            data.count <= limit
        {
            return try stage(data, name: name + "." + ext)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
        ]
        let bytes = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
            let writer = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure("无法转换照片") }
        CGImageDestinationAddImage(
            writer, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw Failure("无法写入照片") }
        return try stage(bytes as Data, name: name + ".jpg")
    }
    static func copy(_ source: URL) async throws -> Attachment {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let attrs = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true, (1...limit).contains(attrs.fileSize ?? 0)
        else { throw Failure("请选择非空且不超过 32 MiB 的文件。") }
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        if ["heic", "heif", "avif", "tif", "tiff"].contains(source.pathExtension.lowercased()) {
            return try await photo(data, name: source.deletingPathExtension().lastPathComponent)
        }
        return try stage(data, name: source.lastPathComponent)
    }
    func remove() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    static func clear() { try? FileManager.default.removeItem(at: root) }
}

actor TranscriptCache {
    static let shared = TranscriptCache()
    private func folder(_ id: UUID) -> URL {
        URL.cachesDirectory.appending(path: "Transcripts/\(id.uuidString)", directoryHint: .isDirectory)
    }
    private func file(_ id: UUID, _ chat: String) -> URL {
        folder(id).appending(component: Data(chat.utf8).sha256)
    }
    func save<T: Encodable>(_ value: T, computer: UUID, chat: String = "") {
        guard !Task.isCancelled else { return }
        do {
            try FileManager.default.createDirectory(at: folder(computer), withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(
                to: file(computer, chat), options: [.atomic, .completeFileProtection])
        } catch { return }
    }
    func read<T: Decodable>(_ type: T.Type, computer: UUID, chat: String = "") -> T? {
        try? JSONDecoder().decode(type, from: Data(contentsOf: file(computer, chat)))
    }
    func purge(_ id: UUID) { try? FileManager.default.removeItem(at: folder(id)) }
    func updateCatalog(_ id: UUID, chats: [Chat]) {
        guard !Task.isCancelled else { return }
        save(chats, computer: id)
        var keep = Set(chats.map { file(id, $0.id).lastPathComponent })
        keep.insert(file(id, "").lastPathComponent)
        for url in (try? FileManager.default.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: nil))
            ?? [] where !keep.contains(url.lastPathComponent)
        {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

struct Draft {
    var text = ""
    var files: [Attachment] = []
    var skill: Skill?
    var next: ModelList.Selected?
    var empty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && skill == nil && files.isEmpty
    }
    func message(for t: SessionState, permissions p: Permissions, queue: Bool) -> Command? {
        guard !empty, text.utf16.count <= 16000, files.count <= 8 else { return nil }
        let window = t.windowLinked == true
        let op: String
        if queue {
            guard p.queue, skill == nil, !window || next == nil, files.isEmpty || p.queueAttachments else {
                return nil
            }
            op = window ? "window-queue" : "queue"
        } else {
            guard let send = p.send, files.isEmpty || p.attachments,
                send != "window-follow-up" || (skill == nil && next == nil),
                send != "start" || next == nil || p.model
            else { return nil }
            op = send
        }
        var cmd = Command(threadId: t.id, op: op, text: text, skillId: skill?.id)
        if window {
            cmd.desktopWindow = true
            if op != "start" { cmd.turnId = t.windowTurnId }
        }
        if op == "steer" { cmd.turnId = t.activeTurnId }
        if t.connectionMode == "appServer" { cmd.requireAppServer = true }
        if op == "start" {
            cmd.model = next?.model
            cmd.effort = next?.effort
        }
        return cmd
    }
}
