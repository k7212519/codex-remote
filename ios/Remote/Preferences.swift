import SwiftUI
import UserNotifications

enum Appearance {
    static let cities: [String: (Double, Double)] = [
        "北京": (39.9, 116.4), "上海": (31.2, 121.5), "广州": (23.1, 113.3), "深圳": (22.5, 114.1),
        "成都": (30.6, 104.1), "杭州": (30.3, 120.2), "重庆": (29.6, 106.6), "武汉": (30.6, 114.3),
        "西安": (34.3, 108.9), "香港": (22.3, 114.2), "台北": (25, 121.5), "新加坡": (1.3, 103.8),
        "东京": (35.7, 139.7), "纽约": (40.7, -74), "伦敦": (51.5, -0.1),
    ]
    static func scheme(_ mode: String, city: String, at date: Date) -> ColorScheme? {
        switch mode {
        case "dark": return .dark
        case "light": return .light
        case "solar":
            guard let (lat, lon) = cities[city], let zone = TimeZone(secondsFromGMT: 0) else { return nil }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = zone
            guard let year = cal.dateInterval(of: .year, for: date) else { return nil }
            let a = 2 * Double.pi * (date.timeIntervalSince(year.start) - 43200) / year.duration
            let eq =
                229.18
                * (0.000075 + 0.001868 * cos(a) - 0.032077 * sin(a) - 0.014615 * cos(2 * a) - 0.040849 * sin(2 * a))
            let dec =
                0.006918 - 0.399912 * cos(a) + 0.070257 * sin(a) - 0.006758 * cos(2 * a) + 0.000907 * sin(2 * a)
                - 0.002697 * cos(3 * a) + 0.00148 * sin(3 * a)
            let minute = date.timeIntervalSince(cal.startOfDay(for: date)) / 60
            let angle = (minute + eq + 4 * lon - 720) * Double.pi / 720
            let rad = lat * Double.pi / 180
            return sin(rad) * sin(dec) + cos(rad) * cos(dec) * cos(angle) < cos(90.833 * Double.pi / 180)
                ? .dark : .light
        default: return nil
        }
    }
}

struct Preferences: View {
    let session: Workspace
    @AppStorage("theme") var theme = "system"
    @AppStorage("font") var font = 17
    @AppStorage("city") var city = "北京"
    @AppStorage("notify") var notify = false
    @State private var clearing = false
    var body: some View {
        Form {
            Section("显示") {
                Picker("外观", selection: $theme) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                    Text("按日出日落切换").tag("solar")
                }
                if theme == "solar" {
                    Picker("城市", selection: $city) {
                        ForEach(Appearance.cities.keys.sorted(), id: \.self) { Text($0) }
                    }
                }
                Stepper("消息字号 · \(font)", value: $font, in: 14...24)
            }
            Section {
                VoicePreferences()
                Toggle(
                    "任务结束与追问通知",
                    isOn: Binding(
                        get: { notify },
                        set: { want in
                            if !want {
                                notify = false
                                return
                            }
                            Task {
                                notify =
                                    (try? await UNUserNotificationCenter.current().requestAuthorization(options: [
                                        .alert, .sound,
                                    ])) == true
                                if !notify { session.problem = "请在系统设置中允许通知。" }
                            }
                        }))
            } footer: {
                Text("仅在连接时检测当前聊天的变化。iOS 挂起应用后不再轮询。")
            }
            if session.consent {
                Button("撤回本次连接的数据共享许可", systemImage: "hand.raised") { session.consent = false }
            }
            if !session.demo && session.computer.temporary != true {
                Section {
                    Toggle("离线缓存授权聊天", isOn: Binding(get: { session.canCache }, set: { session.setCache($0) })).disabled(
                        session.computer.passwordRequired)
                    Button("清除聊天缓存", systemImage: "trash", role: .destructive) { clearing = true }
                } footer: {
                    Text(
                        session.computer.passwordRequired
                            ? "Mac 要求访问密码，离线缓存已停用。" : "缓存只保存聊天列表和文字历史，受系统文件保护。关闭后会删除。"
                    )
                }
            }
            Section {
                Button("切换电脑", systemImage: "desktopcomputer") { session.panel = .devices }
                Button("账户剩余额度", systemImage: "gauge.with.dots.needle.33percent") { session.panel = .usage }
                NavigationLink {
                    PrivacyView()
                } label: {
                    Label("隐私与使用说明", systemImage: "hand.raised")
                }
            }
            Section("版本") {
                LabeledContent(
                    "iOS 版本",
                    value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                if !session.demo {
                    LabeledContent("Mac 版本", value: session.version.isEmpty ? "未连接" : session.version)
                }
                Link(destination: URL(string: "itms-apps://apps.apple.com/account/updates")!) {
                    Label("在 App Store 查看更新", systemImage: "arrow.up.right.square")
                }
            }
        }.navigationTitle("设置")
            .confirmationDialog("清除缓存并停用离线阅读？", isPresented: $clearing, titleVisibility: .visible) {
                Button("清除", role: .destructive) { session.setCache(false) }
            }
    }
}

struct Devices: View {
    let session: Workspace
    @State private var address = ""
    @State private var revoke = false
    @State private var leave = false
    var body: some View {
        Form {
            Section(session.computer.name) {
                if !session.demo {
                    TextField("https://内网地址:端口", text: $address).autocorrectionDisabled()
                        .textInputAutocapitalization(.never).keyboardType(.URL)
                    if session.computer.addresses.count > 1 {
                        Picker("已知地址", selection: $address) {
                            ForEach(session.computer.addresses, id: \.self) { Text($0) }
                        }
                    }
                    Button("切换地址", systemImage: "network") {
                        session.changeAddress(address)
                        if session.computer.address == address { session.panel = nil }
                    }.disabled(address == session.computer.address)
                    DisclosureGroup("证书指纹 · SHA-256") {
                        Text(session.computer.fingerprint).font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    if session.computer.passwordRequired {
                        Button("锁定访问", systemImage: "lock") { Task { await session.lock() } }
                    }
                }
                Button(session.demo ? "退出演示" : "返回电脑列表或配对新电脑", systemImage: "desktopcomputer") { leave = true }
            }
            if !session.demo {
                Button("撤销此设备的授权", systemImage: "lock.slash", role: .destructive) { revoke = true }
            }
        }.disabled(session.busy).navigationTitle("电脑")
            .onAppear { address = session.computer.address }
            .confirmationDialog("退出会清除未发送的草稿与附件。", isPresented: $leave, titleVisibility: .visible) {
                Button("确认退出") { session.library.leave() }
            }
            .confirmationDialog("从 Mac 撤销授权并删除本机记录？", isPresented: $revoke, titleVisibility: .visible) {
                Button("撤销授权", role: .destructive) { Task { await session.revoke() } }
            }
    }
}

struct PrivacyView: View {
    var body: some View {
        List {
            if let address = Bundle.main.object(forInfoDictionaryKey: "RemotePrivacyURL") as? String,
                let url = URL(string: address), url.scheme == "https", url.host != nil
            {
                Link("查看完整隐私政策", destination: url)
            }
            Section("连接 Mac") {
                Text("在 Mac 菜单栏点击连接图标，选择「打开主界面」，启用局域网访问，点按「生成配对码」。扫码后输入 Mac 上的八位配对码。请勿分享配对码。")
                Text("选择聊天时会尝试在 Mac 上打开该会话。长按聊天可选择只在手机上查看。仅显示历史时不能控制正在执行的任务。")
            }
            Section("数据去向") {
                Text("本应用通过 HTTPS 与你选择的 Mac 通信，并校验配对证书。发送的消息、文件和回答由 Mac 上的 Codex 处理，可能交给其配置的模型服务。请仅发送有权分享的内容。")
                Text("相机和所选二维码照片只用于本机识别。语音默认在设备上识别，选择其他引擎时可能将录音发送至 Apple、配对的 Mac 或其配置的 Codex 服务。")
            }
            Section("存储和删除") {
                Text("选择记住设备后，授权保存在本机钥匙串。临时配对退出后需重新扫码。访问密码不保存。可选缓存受数据保护，不参与备份。临时附件在退出工作区或重新启动时清理。")
                Text("可在电脑列表清除本地记录，或连接时在「电脑」中撤销授权。只清除本地数据不会删除 Mac 上的文件或聊天。")
            }
        }.navigationTitle("隐私与使用说明").navigationBarTitleDisplayMode(.inline)
    }
}
