import AppKit

// Only used on an explicit local menu action. No launchctl environment
// changes, binary modifications, TCP listeners, or termination of other apps.
enum DirectRuntime {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    // The local desktop transport accepts ws+unix. Keep the localhost
    // authority so the desktop treats this as a local connection.
    static func environment(home: URL) throws -> [String:String] {
        let path = home.appendingPathComponent("app-server-control/app-server-control.sock").path
        guard path.utf8.count < 104, path.rangeOfCharacter(from: CharacterSet(charactersIn: ":%?# ").union(.controlCharacters)) == nil,
              path.utf8.allSatisfy({ $0 < 128 }) else {
            throw Failure(tr("控制套接字路径不适用于当前桌面版，请检查 Codex 数据目录。","Check the Codex data folder. The socket path is incompatible with this desktop version."))
        }
        return ["CODEX_APP_SERVER_WS_URL":"ws+unix://localhost" + path + ":/rpc", "CODEX_HOME":home.path]
    }

    static func prepare(binary: URL, home: URL) throws -> [String:String] {
        let launch = try environment(home: home)
        let fm = FileManager.default
        let dir = home.appendingPathComponent("app-server-control")
        let socket = dir.appendingPathComponent("app-server-control.sock")
        func check(_ url: URL, _ type: FileAttributeType) throws {
            let attrs = try fm.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == type,
                  (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue,
                  mode & 0o077 == 0 else {
                throw Failure(tr("控制套接字或目录权限不符合要求，已取消启动。","Launch canceled. Check the socket and folder permissions."))
            }
        }
        guard fm.isExecutableFile(atPath: binary.path), fm.fileExists(atPath: home.path) else {
            throw Failure(tr("未找到桌面版 Codex 或其数据目录。请先在 ChatGPT 中打开 Codex。","Codex or its data folder was not found. Open Codex in ChatGPT first."))
        }
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try check(dir, .typeDirectory)
        func command(_ args: [String]) -> Process {
            let p = Process()
            p.executableURL = binary
            p.arguments = ["app-server"] + args
            p.currentDirectoryURL = home
            var env = ProcessInfo.processInfo.environment
            env["CODEX_HOME"] = home.path
            p.environment = env
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            return p
        }
        // Never unlink, chmod, or replace another service's endpoint.
        var child: Process?
        if !(try fm.contentsOfDirectory(atPath: dir.path)).contains(socket.lastPathComponent) {
            let server = command(["--listen", "unix://"])
            try server.run()
            child = server
        }
        for _ in 0..<60 {
            if fm.fileExists(atPath: socket.path) { break }
            if child?.isRunning == false { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let target = socket.resolvingSymlinksInPath()
        try check(target.deletingLastPathComponent(), .typeDirectory)
        try check(target, .typeSocket)
        let version = command(["daemon", "version"])
        let output = Pipe()
        version.standardOutput = output
        try version.run()
        for _ in 0..<50 {
            if !version.isRunning { break }
            Thread.sleep(forTimeInterval: 0.06)
        }
        guard !version.isRunning, version.terminationStatus == 0,
              let data = try output.fileHandleForReading.readToEnd(),
              let status = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cli = status["cliVersion"] as? String, !cli.isEmpty,
              status["appServerVersion"] as? String == cli else {
            throw Failure(tr("本机共享服务不可用或与 ChatGPT 的版本不匹配。已有服务未被更改。","The local service is unavailable or incompatible with ChatGPT. Existing services are unchanged."))
        }
        return launch
    }
}

extension Menu {
    // Only the native account switch completion can trigger this restart.
    func restartDesktopAfterSwitch() {
        let identifier = "com.openai.codex"
        guard !restartingDesktop, !preparingDesktop else { return }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier:identifier)
        guard !running.isEmpty else { return }
        func failed(_ detail:String) {
            restartingDesktop = false
            let alert = NSAlert()
            alert.messageText = tr("账号已切换，桌面应用未能自动重启","Account switched. The desktop app could not restart.")
            alert.informativeText = detail
            alert.enableButtonHover()
            alert.runModal()
        }
        guard running.count == 1, let desktop = running.first, let url = desktop.bundleURL else {
            failed(tr("无法确定要重启的 Codex 实例，请手动重新打开。","Could not identify the Codex instance. Reopen it manually."))
            return
        }
        restartingDesktop = true
        // A pending direct launch already owns the relaunch on termination.
        let direct = waitingForExit != nil
        guard desktop.terminate() else {
            failed(tr("桌面应用拒绝退出，请保存工作后手动重启。","The desktop app declined to quit. Save your work and restart it manually."))
            return
        }
        let deadline = Date().addingTimeInterval(30)
        func waitForExit() {
            if !desktop.isTerminated {
                guard Date() < deadline else {
                    failed(tr("桌面应用尚未退出，请检查退出提示并手动重启。","Check for a quit prompt and restart the desktop app manually."))
                    return
                }
                DispatchQueue.main.asyncAfter(deadline:.now()+0.25) { waitForExit() }
                return
            }
            guard !direct, NSRunningApplication.runningApplications(withBundleIdentifier:identifier).isEmpty else {
                restartingDesktop = false
                return
            }
            NSWorkspace.shared.openApplication(at:url,configuration:NSWorkspace.OpenConfiguration()) { app,error in
                DispatchQueue.main.async {
                    self.restartingDesktop = false
                    if app == nil { failed(error?.localizedDescription ?? tr("请手动打开 Codex。","Open Codex manually.")) }
                }
            }
        }
        waitForExit()
    }

    @objc func directLaunch(_ item: NSMenuItem) {
        guard !preparingDesktop, !restartingDesktop else {return}
        let center = NSWorkspace.shared.notificationCenter
        if let observer = waitingForExit {
            center.removeObserver(observer)
            waitingForExit = nil
            item.title = tr("以协议直连启动 ChatGPT…","Launch ChatGPT with Direct Connection…")
            return
        }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") else {
            showDirectError(tr("未找到 ChatGPT 桌面应用。","ChatGPT was not found."))
            return
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first
        let alert = NSAlert()
        alert.messageText = running == nil ? tr("以协议直连启动 ChatGPT？","Launch ChatGPT with a direct connection?") : tr("等待你退出 ChatGPT 后以协议直连重新打开？","Reopen ChatGPT with a direct connection after you quit?")
        alert.informativeText = (running == nil ? "" : tr("请等任务完成后自行按 ⌘Q 退出 ChatGPT。等待期间保持 Codex Remote 运行，可从此菜单取消。\n\n","Wait for tasks to finish, then press ⌘Q in ChatGPT. Keep Codex Remote running. You can cancel from this menu.\n\n")) +
            tr("此模式使用桌面版自带的 Codex 和仅限本机用户的共享服务。服务可在关闭窗口后继续运行。已授权的手机可读取回复、插话和停止任务。不会自动打开局域网访问。","This uses the bundled Codex and a service limited to your local user. The service can keep running after you close the window. Authorized phones can read replies, steer tasks and stop them. LAN access stays unchanged.")
        alert.addButton(withTitle: running == nil ? tr("启动","Launch") : tr("等待退出","Wait for Quit"))
        alert.addButton(withTitle: tr("取消","Cancel"))
        alert.enableButtonHover()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if let running, !running.isTerminated {
            item.title = tr("取消等待 ChatGPT 退出","Cancel Waiting for ChatGPT to Quit")
            waitingForExit = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] event in
                guard let self, let exited = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      exited.processIdentifier == running.processIdentifier, let token = self.waitingForExit else { return }
                center.removeObserver(token)
                self.waitingForExit = nil
                item.title = tr("以协议直连启动 ChatGPT…","Launch ChatGPT with Direct Connection…")
                self.startSharedDesktop(app, item)
            }
        } else { startSharedDesktop(app, item) }
    }

    private func startSharedDesktop(_ app: URL, _ item: NSMenuItem) {
        guard !preparingDesktop else { return }
        preparingDesktop = true
        item.title = tr("正在准备协议直连…","Preparing Direct Connection…")
        let binary = app.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try DirectRuntime.prepare(binary: binary, home: home) }
            DispatchQueue.main.async {
                self.preparingDesktop = false
                item.title = tr("以协议直连启动 ChatGPT…","Launch ChatGPT with Direct Connection…")
                let environment: [String:String]
                do { environment = try result.get() }
                catch { self.showDirectError(error.localizedDescription); return }
                guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").isEmpty else {
                    self.showDirectError(tr("ChatGPT 已启动，无法修改正在运行的连接方式。","ChatGPT is already running. Its connection cannot be changed."))
                    return
                }
                let config = NSWorkspace.OpenConfiguration()
                config.environment = environment
                NSWorkspace.shared.openApplication(at: app, configuration: config) { _, error in
                    if let error { DispatchQueue.main.async { self.showDirectError(error.localizedDescription) } }
                }
            }
        }
    }

    private func showDirectError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = tr("协议直连启动未完成","Direct connection failed")
        alert.informativeText = message
        alert.enableButtonHover()
        alert.runModal()
    }
}
