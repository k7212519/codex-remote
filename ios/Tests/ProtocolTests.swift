import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import Remote

struct ProtocolTests {
    @Test func workRowsOnlyCombineAdjacentIdenticalSummaries() {
        let tool = Event(type: "tool", title: "调用工具")
        let command = Event(type: "tool", title: "执行命令", input: "pwd")
        let note = Event(type: "message", text: "进度", phase: "commentary")
        let rows = WorkRow.grouped([tool, tool, note, tool, command, command, tool, tool])
        #expect(rows.map(\.count) == [2, 1, 1, 1, 1, 2])
        #expect(rows.map(\.id) == [0, 2, 3, 4, 5, 6])
    }

    @Test func recordedProgressIsNotRuntimeAccess() {
        var turn = Turn(
            id: "turn",
            timeline: [
                Event(type: "user", text: "问题"),
                Event(type: "message", text: "第一条进度", phase: "commentary"),
                Event(type: "message", text: "第二条进度", phase: "commentary"),
                Event(type: "message", text: "::browser-complete{}", phase: "commentary"),
                Event(type: "tool", title: "工具"),
            ], status: "interrupted")
        #expect(turn.latestProgress == "第二条进度")
        let state = SessionState(id: "a", connectionMode: "history", historyReady: true, turns: [turn])
        #expect(!state.live && !state.working && Permissions(state, online: true).send == nil)
        turn.completedAtMs = 50
        #expect(turn.latestProgress == nil)
        turn.completedAtMs = nil
        turn.timeline?.append(Event(type: "user", text: "追问"))
        #expect(turn.latestProgress == nil)
        turn.timeline?.append(Event(type: "message", text: "其他进度", phase: "commentary"))
        #expect(turn.latestProgress == "其他进度")
        turn.timeline?.append(Event(type: "message", text: "最终回答", phase: "final_answer"))
        #expect(turn.latestProgress == nil)
    }

    @Test func pairing() throws {
        let raw =
            #"{"address":"https://192.168.1.4:9443","code":"0123456789abcdef0123456789abcdef","fingerprint":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","expiresAt":"2099-01-01T12:30:00.521+00:00","unused":"discard"}"#
        let value = try PairCode.parse(raw)
        let link = "https://mac.example:47832/#remote=192.168.1.4:9443&sha256=\(value.fingerprint)"
        let target = try PairCode.parse(link)
        #expect(target.address == value.address && target.needsPIN && target.fingerprint == value.fingerprint)
        #expect(try target.entering("01234567").code == "01234567")
        #expect(throws: Failure.self) { try target.entering("1234567a") }
        #expect(throws: Failure.self) { try PairCode.parse(String(link.dropLast())) }
        #expect(throws: Failure.self) { try PairCode.parse(link.replacingOccurrences(of: ":9443", with: ":0")) }
        #expect(value.address == "https://192.168.1.4:9443")
        #expect(throws: Failure.self) { try PairCode.parse(raw.replacingOccurrences(of: "2099", with: "2020")) }
        #expect(throws: Failure.self) { try PairCode.parse(raw.replacingOccurrences(of: "https:", with: "http:")) }
        for target in [
            "https://name@192.168.1.4:9443", "https://host:123", "https://1.2.3.4:0", "https://1.2.3.4:9443/path",
            "https://1.2.3.4:99999", "https://1.2.3.4:9443#fragment",
        ] {
            #expect(!PairCode.validAddress(target))
        }
    }

    @Test func idleAndMalformedUpdates() {
        let old = Snapshot(version: 1, deviceId: "mac", threads: [.init(id: "a", turns: [Turn(id: "t")])])
        var idle = Snapshot(version: 2, deviceId: "mac", threads: [], sync: "idle", baseVersion: 1)
        let next = idle.merged(with: old)
        #expect(next?.version == 2)
        #expect(next?.threads.first?.turns?.first?.id == "t")
        #expect(idle.merged(with: next) == nil)
        idle.threads = old.threads
        #expect(idle.merged(with: old) == nil)
        idle.sync = "delta"
        idle.threads[0].turnOrder = ["t", "t"]
        #expect(idle.merged(with: old) == nil)
        idle.threads[0].turnOrder = []
        #expect(idle.merged(with: old) == nil)
        idle.threads[0].turnOrder = ["t"]
        idle.threads[0].turns = [Turn(id: "t"), Turn(id: "t")]
        #expect(idle.merged(with: old) == nil)
    }

    @Test @MainActor func removedChatClearsOnlyItsOwnDraftAndStopsActions() throws {
        let library = Library(testing: true)
        let session = Workspace(.sample, library: library, demo: false)
        let file = try Attachment.stage(Data("example".utf8), name: "test.txt")
        defer { file.remove() }
        session.selected = "a"
        session.thread = .init(id: "a", macSubmit: true)
        session.turns = [Turn(id: "t")]
        session.online = true
        session.drafts = ["a": Draft(text: "private", files: [file]), "b": Draft(text: "keep")]
        session.panel = .controls
        session.applyCatalog(Catalog(threads: [Chat(id: "b", name: "Other")]))
        #expect(session.selected == nil && session.turns.isEmpty && session.thread == nil)
        #expect(!session.online && session.panel == nil && session.permissions.send == nil)
        #expect(session.drafts["a"] == nil && session.drafts["b"]?.text == "keep")
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
    }

    @Test func patches() throws {
        let t = SessionState(
            id: "t", connectionMode: "appServer", ready: true, streaming: true, activeTurnId: "x",
            turns: [Turn(id: "a"), Turn(id: "b")])
        let old = Snapshot(version: 1, deviceId: "mac", threads: [t])
        var patch = Snapshot(
            version: 2, deviceId: "mac", threads: [SessionState(id: "t", activeTurnId: "x", streamReply: "test")],
            sync: "stream", baseVersion: 1)
        #expect(patch.merged(with: old)?.threads.first?.reply == "test")
        patch.threads[0].activeTurnId = "other"
        #expect(patch.merged(with: old) == nil)
        patch.sync = "delta"
        patch.threads = [.init(id: "t", turns: [Turn(id: "c")], turnOrder: ["c", "b"])]
        #expect(patch.merged(with: old)?.threads.first?.turns?.map(\.id) == ["c", "b"])
        patch.baseVersion = 0
        #expect(patch.merged(with: old) == nil)
        patch.baseVersion = 1
        patch.threads[0].turnOrder = ["d"]
        #expect(patch.merged(with: old) == nil)
        patch.deviceId = "other"
        patch.threads[0].turnOrder = []
        #expect(patch.merged(with: old) == nil)
    }

    @Test func windowPermissions() {
        var window = SessionState(
            id: "t", connectionMode: "window", ready: false, macSubmit: true, windowLinked: true, windowBusy: true,
            windowDraft: true, protocolQueue: true)
        let draft = Draft(text: "继续")
        #expect(!Permissions(window, online: true).interrupt)
        window.windowTurnId = "x"
        let blocked = Permissions(window, online: true)
        #expect(blocked.send == nil && blocked.queue && blocked.interrupt)
        let queue = draft.message(for: window, permissions: blocked, queue: true)
        #expect(queue?.op == "window-queue" && queue?.desktopWindow == true && queue?.turnId == "x")
        let old = Snapshot(version: 1, deviceId: "d", threads: [window])
        window.windowDraft = false
        let patch = Snapshot(version: 2, deviceId: "d", threads: [window], sync: "window", baseVersion: 1)
        #expect(patch.merged(with: old)?.threads.first?.windowDraft == false)
        #expect(Permissions(window, online: true).send == "window-follow-up")
        #expect(Permissions(window, online: false).send == nil)
        #expect(Permissions(window, online: false).queue == false)
    }

    @Test func historyDoesNotGrantControl() {
        var t = SessionState(
            id: "a", connectionMode: "offline", ready: true, historyReady: true, capabilities: ["start": true])
        #expect(Permissions(t, online: true).send == nil)
        t.connectionMode = "history"
        t.ready = false
        #expect(Permissions(t, online: true).send == nil)
        t.macSubmit = true
        #expect(!t.live && Permissions(t, online: true).send == "start")
        t.recordedActivity = .init(label: "执行中")
        #expect(Permissions(t, online: true).send == nil)
        t.metadataOnly = true
        #expect(!Permissions(t, online: true).attachments)
    }

    @Test func delivery() {
        let t = SessionState(
            id: "a", connectionMode: "appServer", ready: true, activeTurnId: "turn",
            capabilities: ["steer": true, "interrupt": true, "model": true])
        let draft = Draft(text: "继续", next: .init(model: "model", effort: "high"))
        let cmd = draft.message(for: t, permissions: Permissions(t, online: true), queue: false)
        #expect(cmd?.op == "steer" && cmd?.turnId == "turn" && cmd?.model == nil && cmd?.requireAppServer == true)
        #expect(draft.message(for: t, permissions: Permissions(t, online: false), queue: false) == nil)
        #expect(
            Draft(text: String(repeating: "🌍", count: 8001)).message(
                for: t, permissions: Permissions(t, online: true), queue: false) == nil)
    }

    @Test func audioConversion() async throws {
        let file = try Attachment.location("fixture.wav")
        defer { Attachment(url: file).remove() }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let samples = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
        samples.frameLength = 48000
        for channel in 0..<2 { samples.floatChannelData?[channel].initialize(repeating: 0, count: 48000) }
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: samples)
        let data = try await SpeechService.pcm(file)
        #expect(abs(data.count - 48000) < 100)
    }
}

struct StorageTests {
    @Test func cacheIsolation() async {
        let cache = TranscriptCache.shared
        let id = UUID()
        await cache.save([Turn(id: "one")], computer: id, chat: "../thread")
        let saved = await cache.read([Turn].self, computer: id, chat: "../thread")
        #expect(saved?.first?.id == "one")
        let other = await cache.read([Turn].self, computer: UUID(), chat: "../thread")
        #expect(other == nil)
        await cache.save([Turn(id: "two")], computer: id, chat: "keep")
        await cache.updateCatalog(id, chats: [Chat(id: "keep", name: "Allowed")])
        let kept = await cache.read([Turn].self, computer: id, chat: "keep")
        let catalog = await cache.read([Chat].self, computer: id)
        #expect(kept?.first?.id == "two" && catalog?.first?.id == "keep")
        let purged = await cache.read([Turn].self, computer: id, chat: "../thread")
        #expect(purged == nil)
        await cache.purge(id)
    }

    @MainActor @Test func chatDrafts() {
        let library = Library(testing: true)
        library.open(.sample, demo: true)
        guard let session = library.current else {
            Issue.record("演示不可用")
            return
        }
        session.choose("a")
        session.draft.text = "first"
        session.choose("b")
        #expect(session.draft.empty)
        session.draft.text = "second"
        session.choose("a")
        #expect(session.draft.text == "first")
        session.close()
        #expect(session.drafts.isEmpty)
    }

    @Test func invalidFile() {
        #expect(throws: Failure.self) { try Attachment.location("..") }
        #expect(throws: Failure.self) { try Attachment.stage(Data(), name: "empty.txt") }
    }
}

struct PhotoTests {
    @Test func nativeImageTranscoding() async throws {
        let bytes = NSMutableData()
        let dest = try #require(
            CGImageDestinationCreateWithData(bytes, UTType.tiff.identifier as CFString, 1, nil))
        let context = try #require(
            CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        let file = try await Attachment.photo(bytes as Data)
        defer { file.remove() }
        #expect(file.url.pathExtension == "jpg")
        let data = try Data(contentsOf: file.url)
        #expect(data.starts(with: [0xff, 0xd8]))
    }
}
