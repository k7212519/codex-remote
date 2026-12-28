import AVFoundation
import Speech
import SwiftUI

struct VoicePreferences: View {
    @AppStorage("voice") var engine = "local"
    @AppStorage("language") var language = "zh-CN"
    var body: some View {
        Picker("语音输入", selection: $engine) {
            Text("设备离线识别").tag("local")
            Text("Apple 系统识别").tag("apple")
            Text("Mac 离线中文").tag("mac")
            Text("Codex 在线转写").tag("codex")
        }
        if engine == "apple" || engine == "local" {
            Picker("识别语言", selection: $language) {
                Text("普通话").tag("zh-CN")
                Text("粤语").tag("zh-HK")
                Text("英语").tag("en-US")
                Text("日语").tag("ja-JP")
            }
        }
    }
}

struct VoiceInput: View {
    let session: Workspace
    @Environment(\.scenePhase) var phase
    @AppStorage("voice") var engine = "local"
    @AppStorage("language") var language = "zh-CN"
    @State var recorder: AVAudioRecorder?
    @State var recording: URL?
    @State var importing = false
    @State var elapsed = 0
    @State var task: Task<Void, Never>?
    @State var confirm = false
    @State var status = ""
    @State var result = ""
    @State private var recognition: SFSpeechRecognitionTask?
    var warning: String {
        switch engine {
        case "mac": return "这段录音将发送到「\(session.computer.name)」，由 Mac 本地处理。"
        case "codex": return "这段录音将通过「\(session.computer.name)」发送给 Codex 在线转写，可能产生费用。"
        case "apple": return "系统识别可能将这段录音发送给 Apple。"
        default: return "语音只在此设备处理，首次使用可能需要下载系统语言资源。"
        }
    }
    var body: some View {
        Form {
            Section {
                VoicePreferences().disabled(task != nil || recorder != nil)
            } footer: {
                Text(warning)
            }
            Section {
                if recorder != nil {
                    Button("停止录音 · \(elapsed) / 60 秒", systemImage: "stop.circle.fill", role: .destructive) {
                        stop()
                    }
                } else if task == nil {
                    Button("开始录音", systemImage: "mic.fill") { Task { await record() } }
                    Button("从文件导入录音", systemImage: "folder") { importing = true }
                    if engine == "local" {
                        Button("准备离线语言资源", systemImage: "arrow.down.circle") {
                            task = Task {
                                defer { task = nil }
                                do {
                                    _ = try await SpeechService.module(language)
                                    status = "语言资源已就绪"
                                } catch { status = error.localizedDescription }
                            }
                        }
                    }
                } else {
                    ProgressView("正在处理…")
                }
            } footer: {
                Text("最长 60 秒。转写完成后可以修改内容，再插入草稿。")
            }
            if recording != nil && recorder == nil && task == nil {
                Button("转写这段录音", systemImage: "waveform") {
                    if engine == "local" { convert() } else { confirm = true }
                }
            }
            if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            if !result.isEmpty {
                TextEditor(text: $result).frame(minHeight: 110)
                Button("插入草稿", systemImage: "text.badge.plus") {
                    session.draft.text += result
                    session.panel = nil
                }.disabled(session.draft.text.utf16.count + result.utf16.count > 16000)
            }
        }.navigationTitle("语音输入")
            .confirmationDialog(warning, isPresented: $confirm, titleVisibility: .visible) {
                Button("同意并转写") { convert() }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { selection in
                Task {
                    do {
                        let file = try await Attachment.copy(selection.get())
                        clean()
                        recording = file.url
                        status = file.name
                    } catch { status = error.localizedDescription }
                }
            }
            .task(id: recorder != nil) {
                while let recorder, !Task.isCancelled {
                    if !recorder.isRecording {
                        stop()
                        return
                    }
                    elapsed = Int(recorder.currentTime)
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            .onChange(of: phase) { _, p in if p == .background { stop() } }
            .onDisappear {
                task?.cancel()
                recognition?.cancel()
                stop()
                clean()
            }
    }
    func clean() {
        if let url = recording { Attachment(url: url).remove() }
        recording = nil
        result = ""
        status = ""
    }
    func record() async {
        guard await AVAudioApplication.requestRecordPermission() else {
            status = "请在设置中允许麦克风访问。"
            return
        }
        clean()
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record, mode: .measurement)
            try audio.setActive(true)
            let url = try Attachment.location("voice.wav")
            let rec = try AVAudioRecorder(
                url: url,
                settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 24000, AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                ])
            guard rec.record(forDuration: 60) else { throw Failure("无法开始录音") }
            elapsed = 0
            recording = url
            recorder = rec
        } catch {
            status = error.localizedDescription
            try? AVAudioSession.sharedInstance().setActive(false)
        }
    }
    func stop() {
        guard let recorder else { return }
        recorder.stop()
        self.recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = "录音已准备好"
    }
    func convert() {
        guard let recording else { return }
        task = Task {
            defer { task = nil }
            do {
                status = ""
                let file = try AVAudioFile(forReading: recording)
                guard (0.1...60.01).contains(Double(file.length) / file.processingFormat.sampleRate) else {
                    throw Failure("录音应为 0.1 到 60 秒。")
                }
                switch engine {
                case "local": result = try await SpeechService.transcribe(recording, language)
                case "apple": result = try await recognize(recording)
                default:
                    guard session.online, let api = session.api,
                        engine == "mac" ? session.macOffline : session.codexVoice
                    else { throw Failure("请连接支持所选转写方式的 Mac。") }
                    let data = try await SpeechService.pcm(recording)
                    result = try await api.dictate(data, engine: engine)
                }
                if result.isEmpty { status = "没有识别到文字" }
            } catch { status = error.localizedDescription }
        }
    }
    func recognize(_ url: URL) async throws -> String {
        let allowed = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { value in continuation.resume(returning: value == .authorized)
            }
        }
        try Task.checkCancellation()
        guard allowed, let service = SFSpeechRecognizer(locale: Locale(identifier: language)), service.isAvailable
        else { throw Failure("系统语音识别不可用，请检查权限或选择其他语言。") }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        recognition = service.recognitionTask(with: request) { result, error in
            if let error {
                continuation.finish(throwing: error)
            } else if let result, result.isFinal {
                continuation.yield(result.bestTranscription.formattedString)
                continuation.finish()
            }
        }
        defer {
            recognition?.cancel()
            recognition = nil
        }
        for try await text in stream { return text }
        throw CancellationError()
    }
}

enum SpeechService {
    static func module(_ language: String) async throws -> SpeechTranscriber {
        guard SpeechTranscriber.isAvailable,
            let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language))
        else { throw Failure("此设备暂不支持该语言的离线识别，请选择其他语言或引擎。") }
        let module = SpeechTranscriber(locale: locale, preset: .transcription)
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await install.downloadAndInstall()
        }
        return module
    }
    static func transcribe(_ url: URL, _ language: String) async throws -> String {
        let transcriber = try await module(language)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let audio = try AVAudioFile(forReading: url)
        try await analyzer.start(inputAudioFile: audio, finishAfterFile: true)
        var text = ""
        for try await item in transcriber.results {
            if Task.isCancelled {
                await analyzer.cancelAndFinishNow()
                throw CancellationError()
            }
            text += String(item.text.characters)
        }
        return text
    }
    static func pcm(_ url: URL) async throws -> Data {
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        guard source.channelCount <= 8, source.sampleRate <= 192000, file.length > 0,
            Double(file.length) / source.sampleRate <= 60.01,
            let format = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true),
            let converter = AVAudioConverter(from: source, to: format),
            let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_440_000)
        else { throw Failure("不支持的录音格式") }
        var error: NSError?
        let result = converter.convert(to: output, error: &error) { count, status in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: min(count, 8192)),
                (try? file.read(into: buffer)) != nil, buffer.frameLength > 0
            else {
                status.pointee = .endOfStream
                return nil
            }
            status.pointee = .haveData
            return buffer
        }
        guard result != .error, let samples = output.int16ChannelData?[0], output.frameLength >= 2400 else {
            throw Failure("录音转换失败")
        }
        return Data(bytes: samples, count: Int(output.frameLength) * 2)
    }
}
