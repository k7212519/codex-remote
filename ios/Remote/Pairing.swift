import AVFoundation
import PhotosUI
import SwiftUI
import Vision
import VisionKit

private struct LinkArt: View {
    @Environment(\.accessibilityReduceMotion) var reduce
    var body: some View {
        ZStack {
            ForEach(0..<3) { n in
                Circle().stroke(.indigo.opacity(0.15 - Double(n) * 0.036), lineWidth: 1)
                    .frame(width: CGFloat(182 + n * 73))
            }
            VStack(spacing: 0) {
                ZStack {
                    RoundedRectangle(cornerRadius: 17).fill(
                        .linearGradient(
                            colors: [Color(red: 0.25, green: 0.49, blue: 1), .indigo], startPoint: .topLeading,
                            endPoint: .bottomTrailing))
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 4) { ForEach(0..<3) { _ in Circle().frame(width: 5) } }
                        Image(systemName: "terminal.fill").font(.system(size: 35))
                        HStack(spacing: 5) {
                            Capsule().frame(width: 46, height: 5)
                            Capsule().frame(width: 26, height: 5).opacity(0.6)
                        }
                    }.foregroundStyle(.white).frame(maxWidth: .infinity, alignment: .leading).padding(17)
                }.frame(width: 176, height: 115).overlay(
                    RoundedRectangle(cornerRadius: 17).stroke(.white.opacity(0.7), lineWidth: 2))
                RoundedRectangle(cornerRadius: 6).fill(.indigo.gradient).frame(width: 196, height: 8)
            }.shadow(color: .indigo.opacity(0.26), radius: 15, y: 10).offset(x: -16)
            ZStack {
                RoundedRectangle(cornerRadius: 18).fill(
                    .linearGradient(
                        colors: [.white, Color(red: 0.8, green: 0.88, blue: 1)], startPoint: .top,
                        endPoint: .bottom
                    ))
                VStack(spacing: 10) {
                    Capsule().frame(width: 20, height: 5).foregroundStyle(.black.opacity(0.8))
                    Image(systemName: "bubble.left.and.bubble.right.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.indigo, .cyan).font(.title)
                    Capsule().frame(width: 30, height: 4).foregroundStyle(.indigo.opacity(0.25))
                    Capsule().frame(width: 22, height: 4).foregroundStyle(.indigo.opacity(0.25))
                    Spacer(minLength: 2)
                }.padding(.vertical, 8)
            }.frame(width: 64, height: 115).overlay(
                RoundedRectangle(cornerRadius: 18).stroke(.white, lineWidth: 3)
            )
            .shadow(color: .indigo.opacity(0.35), radius: 12, y: 10).rotationEffect(.degrees(9)).offset(
                x: 76, y: 17)
            Image(systemName: "wifi").font(.title3.bold()).foregroundStyle(.indigo)
                .symbolEffect(.variableColor.iterative, options: .repeating.speed(0.5), isActive: !reduce)
                .padding(12).background(.background, in: Circle()).shadow(
                    color: .indigo.opacity(0.18), radius: 9, y: 5
                ).offset(x: 35, y: -65)
        }.frame(height: 224).accessibilityHidden(true)
    }
}

struct Welcome: View {
    @Bindable var library: Library
    @State private var scan = false
    @State private var paste = false
    @State private var privacy = false
    @State private var busy = false
    @State private var raw = ""
    @State private var photo: PhotosPickerItem?
    @State private var pin = ""
    @State private var candidate: PairCode?
    @State private var imported = ""
    @State private var removing: Computer?
    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 24) {
                        if library.computers.isEmpty {
                            Spacer(minLength: 0).frame(maxHeight: geo.size.height > 950 ? 120 : 0)
                            LinkArt()
                            VStack(spacing: 12) {
                                Text("连接你的 Mac").font(.largeTitle.bold())
                                Text("在同一网络下，打开 Mac 端的「远程连接」，点按「生成配对码」。")
                                    .foregroundStyle(.secondary).lineSpacing(4).fixedSize(
                                        horizontal: false, vertical: true)
                            }.multilineTextAlignment(.center)
                        } else {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("我的电脑").font(.largeTitle.bold())
                                ForEach(library.computers) { pc in
                                    HStack {
                                        Button {
                                            library.open(pc)
                                        } label: {
                                            HStack(spacing: 14) {
                                                Image(systemName: "desktopcomputer").font(.title)
                                                VStack(alignment: .leading) {
                                                    Text(pc.name).font(.headline).foregroundStyle(.primary)
                                                    Text(pc.address).font(.footnote).foregroundStyle(.secondary)
                                                }
                                                Spacer()
                                            }.contentShape(Rectangle())
                                        }.buttonStyle(.plain)
                                        Menu {
                                            Button("清除本地记录", systemImage: "trash", role: .destructive) {
                                                removing = pc
                                            }
                                        } label: {
                                            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                                        }
                                    }.padding(.leading).padding(.trailing, 4).padding(.vertical, 10).background(
                                        .background, in: .rect(cornerRadius: 21))
                                }
                            }
                        }
                        VStack(spacing: 12) {
                            Button {
                                startScan()
                            } label: {
                                Label("扫描配对码", systemImage: "qrcode.viewfinder").font(.headline).frame(
                                    maxWidth: .infinity
                                ).padding(.vertical, 6)
                            }.buttonStyle(.glassProminent).controlSize(.large)
                            HStack(spacing: 12) {
                                PhotosPicker(selection: $photo, matching: .images) {
                                    Label("从照片导入", systemImage: "photo").frame(maxWidth: .infinity)
                                }
                                Button {
                                    paste = true
                                } label: {
                                    Label("粘贴配对码", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity)
                                }
                            }.font(.subheadline.weight(.medium)).buttonStyle(.glass).controlSize(.large)
                        }.disabled(!library.ready || busy)
                        Label("加密直连 · 核对证书指纹", systemImage: "lock.shield").foregroundStyle(.secondary).font(
                            .footnote)
                        if !library.ready { Button("重试读取钥匙串", systemImage: "key") { library.reload() } }
                        if busy { ProgressView("正在配对…") }
                        Spacer(minLength: 12).frame(maxHeight: 60)
                        Button("体验演示工作区", systemImage: "play.circle") { library.open(.sample, demo: true) }.font(
                            .subheadline.weight(.medium)
                        )
                        .disabled(busy)
                    }.frame(maxWidth: 420).padding(.horizontal, 24).padding(.vertical, 26)
                        .frame(maxWidth: .infinity, minHeight: min(geo.size.height, 940))
                }
            }
            .background {
                ZStack {
                    Color(uiColor: .systemGroupedBackground)
                    RadialGradient(
                        colors: [.cyan.opacity(0.16), .indigo.opacity(0.07), .clear],
                        center: UnitPoint(x: 0.48, y: 0.31), startRadius: 0, endRadius: 420)
                }.ignoresSafeArea()
            }
            .navigationTitle("Codex Remote").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("隐私与帮助", systemImage: "info.circle") { privacy = true } }
            .sheet(isPresented: $privacy) {
                NavigationStack { PrivacyView().toolbar { Button("完成") { privacy = false } } }
            }
            .sheet(isPresented: $paste, onDismiss: finishImport) {
                NavigationStack {
                    Form {
                        Section("配对链接") {
                            TextEditor(text: $raw).frame(minHeight: 140).autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                        }
                        Button("继续", systemImage: "arrow.right") {
                            imported = raw
                            paste = false
                            raw = ""
                        }.disabled(raw.isEmpty)
                    }.navigationTitle("粘贴配对码").navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            Button("取消") {
                                raw = ""
                                paste = false
                            }
                        }
                }.presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $scan, onDismiss: finishImport) {
                NavigationStack {
                    Scanner { value in
                        imported = value
                        scan = false
                    }.ignoresSafeArea(edges: .bottom)
                        .navigationTitle("扫描 Mac 上的二维码").navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("取消") { scan = false } }
                }
            }
            .onChange(of: photo) { _, item in
                guard let item else { return }
                Task {
                    defer { photo = nil }
                    do {
                        guard let data = try await item.loadTransferable(type: Data.self) else {
                            throw Failure("无法读取照片")
                        }
                        var request = DetectBarcodesRequest()
                        request.symbologies = [.qr]
                        let codes = try await request.perform(on: data)
                        guard let value = codes.first?.payloadString else { throw Failure("照片中没有二维码。") }
                        prepare(value)
                    } catch { library.problem = error.localizedDescription }
                }
            }
            .alert(
                "配对此 Mac？", isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }),
                presenting: candidate
            ) { code in
                if code.needsPIN {
                    TextField("八位配对码", text: $pin).keyboardType(.numberPad).textContentType(.oneTimeCode)
                }
                Button("配对并记住设备") { connect(code, remember: true) }
                Button("仅本次连接") { connect(code, remember: false) }
                Button("取消", role: .cancel) {}
            } message: { code in
                Text("\(code.address)\nSHA-256\n\(code.fingerprint)\n仅扫描自己信任的 Mac。选择记住设备会将授权保存在本机钥匙串。")
            }
            .confirmationDialog(
                "清除授权和缓存？Mac 上的授权仍需单独撤销。",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible, presenting: removing
            ) { pc in
                Button("清除本地记录", role: .destructive) { library.forget(pc) }
            }
        }
    }
    func finishImport() {
        if !imported.isEmpty { prepare(imported) }
        imported = ""
        raw = ""
    }
    func prepare(_ text: String) {
        pin = ""
        do { candidate = try PairCode.parse(text) } catch { library.problem = error.localizedDescription }
    }
    func connect(_ candidate: PairCode, remember: Bool) {
        let pin = self.pin
        self.pin = ""
        busy = true
        Task {
            defer { busy = false }
            do {
                let pc = try await Gateway.pair(
                    candidate.entering(pin), name: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone", remember: remember
                )
                if remember {
                    do { try library.save(pc) } catch {
                        let api = Gateway(address: pc.address, fingerprint: pc.fingerprint, token: pc.token)
                        try? await api.delete("session")
                        throw error
                    }
                }
                library.open(pc)
            } catch { library.problem = error.localizedDescription }
        }
    }
    func startScan() {
        Task {
            guard DataScannerViewController.isSupported else {
                library.problem = "此设备无法实时扫描，请从照片导入二维码。"
                return
            }
            guard await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable else {
                library.problem = "请在系统设置中允许相机访问，或从照片导入。"
                return
            }
            scan = true
        }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    var found: (String) -> Void
    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var callback: ((String) -> Void)?
        func dataScanner(
            _ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]
        ) {
            for item in addedItems {
                if case .barcode(let code) = item, let value = code.payloadStringValue {
                    scanner.stopScanning()
                    callback?(value)
                    callback = nil
                    return
                }
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let view = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .accurate,
            recognizesMultipleItems: false)
        context.coordinator.callback = found
        view.delegate = context.coordinator
        Task { do { try view.startScanning() } catch { found("scanner-unavailable") } }
        return view
    }
    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ view: DataScannerViewController, coordinator: Coordinator) {
        view.stopScanning()
    }
}
