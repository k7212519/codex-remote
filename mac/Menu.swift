import AppKit
import CoreImage

@_silgen_name("codex_remote_run") private func runManager() -> Int32
typealias Object = [String: Any]

// Template artwork uses the menu bar's system tint, including when selected.
private func connectionSymbol() -> NSImage {
    let image = NSImage(size: NSSize(width: 22, height: 18), flipped: false) { _ in
        NSColor.black.set()
        // Keep the monochrome link shallow enough to fit the menu bar.
        let link = NSBezierPath()
        link.lineWidth = 2.75
        link.lineCapStyle = .round
        link.lineJoinStyle = .round
        link.move(to: NSPoint(x: -2, y: 4.5))
        link.appendArc(withCenter: NSPoint(x: -5.5, y: 0), radius: 4.5, startAngle: 90, endAngle: 270)
        link.line(to: NSPoint(x: -2, y: -4.5))
        link.move(to: NSPoint(x: 2, y: -4.5))
        link.appendArc(withCenter: NSPoint(x: 5.5, y: 0), radius: 4.5, startAngle: -90, endAngle: 90)
        link.line(to: NSPoint(x: 2, y: 4.5))
        link.move(to: NSPoint(x: -4, y: 0))
        link.line(to: NSPoint(x: 4, y: 0))
        var transform = AffineTransform(translationByX: 11, byY: 9)
        transform.rotate(byDegrees: 30)
        transform.scale(0.93)
        link.transform(using: transform)
        link.stroke()
        return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "Codex Remote"
    return image
}

private final class WindowDragArea: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

final class Menu: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var item: NSStatusItem!
    var window: NSWindow!
    var panel: Settings!
    var token = ""
    private var accountsToken = ""
    var closing = false
    var waitingForExit: NSObjectProtocol?
    var preparingDesktop = false
    var restartingDesktop = false
    let session = URLSession(configuration:.ephemeral)
    var origin = ""
    var attempts = 0
    let data = ProcessInfo.processInfo.environment["CODEX_REMOTE_DATA_DIR"].map(URL.init(fileURLWithPath:)) ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexRemote")
    private func installMainMenu() {
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }
        let app = submenu("Codex Remote")
        app.addItem(withTitle: tr("关于 Codex Remote","About Codex Remote"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: tr("设置…","Settings…"), action: #selector(preferences), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: tr("隐藏 Codex Remote","Hide Codex Remote"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: tr("退出 Codex Remote","Quit Codex Remote"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu(tr("编辑","Edit"))
        edit.addItem(withTitle: tr("撤销","Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: tr("重做","Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: tr("剪切","Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: tr("拷贝","Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: tr("粘贴","Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: tr("全选","Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let windows = submenu(tr("窗口","Window"))
        windows.addItem(withTitle: tr("最小化","Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: tr("关闭窗口","Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windows.addItem(withTitle: tr("显示主窗口","Show Main Window"), action: #selector(show), keyEquivalent: "1").target = self
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
    }
    func installMenus() {
        installMainMenu()
        let menu = item.menu ?? NSMenu()
        let existing = menu.items
        menu.removeAllItems()
        menu.addItem(.separator())
        menu.addItem(panel.autoContinueMenuItem())
        menu.addItem(.separator())
        let style = NSImage.SymbolConfiguration(pointSize: 15, weight: .bold)
        func addItem(_ title: String, _ icon: String, _ action: Selector, key: String = "") {
            // Keep the same item while a direct launch is waiting for ChatGPT to quit.
            let entry = existing.first { $0.action == action } ?? NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.title = title
            menu.addItem(entry)
            entry.target = self
            entry.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?.withSymbolConfiguration(style)
        }
        addItem(tr("打开主界面","Open Main Window"), "dot.radiowaves.left.and.right", #selector(overview))
        addItem(tr("设置…","Settings…"), "gearshape", #selector(preferences), key: ",")
        let directTitle = waitingForExit != nil ? tr("取消等待 ChatGPT 退出","Cancel Waiting for ChatGPT to Quit") :
            preparingDesktop ? tr("正在准备协议直连…","Preparing Direct Connection…") : tr("以协议直连启动 ChatGPT…","Launch ChatGPT with Direct Connection…")
        addItem(directTitle, "bolt.horizontal.circle", #selector(directLaunch(_:)))
        addItem(tr("授权窗口辅助同步…","Allow Window Sync…"), "arrow.triangle.2.circlepath", #selector(authorize))
        menu.addItem(.separator())
        addItem(tr("退出 Codex Remote","Quit Codex Remote"), "power", #selector(quit), key: "q")

        menu.delegate = panel
        item.menu = menu
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = connectionSymbol()
        item.button?.toolTip = "Codex Remote"
        window = NSWindow(contentRect:NSRect(x:0,y:0,width:890,height:604),styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],backing:.buffered,defer:false)
        window.title = "Codex Remote"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.minSize = NSSize(width:690,height:490)
        window.center()
        let content = window.contentView!
        panel = Settings(frame:content.bounds)
        panel.autoresizingMask = [.width,.height]
        panel.owner = self
        installMenus()
        content.addSubview(panel)
        let dragArea = WindowDragArea(frame: NSRect(
            x: 8, y: content.bounds.maxY - 80, width: content.bounds.width - 16, height: 72
        ))
        dragArea.autoresizingMask = [.width, .minYMargin]
        content.addSubview(dragArea)
        let base = Bundle.main.resourceURL!.appendingPathComponent("desktop-plugin")
        guard FileManager.default.changeCurrentDirectoryPath(base.path) else { fail();return }
        DispatchQueue.global(qos:.userInitiated).async {
            let code = runManager()
            DispatchQueue.main.async {
                if self.closing { NSApp.reply(toApplicationShouldTerminate:true) }
                else if code != 0 { self.fail() }
                else { self.closing = true; self.quit() }
            }
        }
        connect()
    }
    func connect(){
        if let bytes = try? Data(contentsOf:data.appendingPathComponent("manager.local.json")),
           let e = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
           let pid = e["pid"] as? Int32, pid == ProcessInfo.processInfo.processIdentifier,
           let url = e["origin"] as? String, let token = e["token"] as? String,
           url.range(of:"^http://127[.]0[.]0[.]1:[0-9]+$", options:.regularExpression) != nil,
           token.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil,
           URL(string:url) != nil {
            origin=url
            self.token=token
            self.accountsToken=e["accountsToken"] as? String ?? ""
            panel.refresh()
            Timer.scheduledTimer(withTimeInterval:2,repeats:true){ [weak self] _ in
                guard let self,self.window.isVisible else{return}
                self.panel.refresh()
            }
            if AppPreferences.showAtLaunch && !window.isVisible { overview() }
            return
        }
        attempts += 1
        if attempts>75 { fail(); return }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.12){self.connect()}
    }
    func call(_ route:String,_ body:Object? = nil,_ completion:@escaping (Object)->Void) {
        guard !token.isEmpty,let url=URL(string:origin+"/api/"+route) else{completion(["error":tr("正在连接本机服务","Connecting to local service")]);return}
        var req=URLRequest(url:url)
        req.setValue("Bearer "+(route=="accounts" ? accountsToken : token),forHTTPHeaderField:"Authorization")
        if let body {
            req.httpMethod="POST"
            req.httpBody=try? JSONSerialization.data(withJSONObject:body)
            req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        }
        session.dataTask(with:req){data,response,error in
            let value=data.flatMap{try? JSONSerialization.jsonObject(with:$0) as? Object}
            // Deliver account updates while AppKit tracks the open status menu.
            let reply = value ?? ["error":tr("连接服务暂时不可用","Connection service unavailable")]
            if route == "accounts" {
                RunLoop.main.perform(inModes: [.common]) { completion(reply) }
            } else {
                DispatchQueue.main.async { completion(reply) }
            }
        }.resume()
    }
    func fail(){
        let alert=NSAlert()
        alert.messageText=tr("远程连接启动失败","Could not start Codex Remote")
        alert.informativeText=tr("请检查管理端口或是否已有旧版在运行。","Check the management port and whether another copy is running.")
        alert.enableButtonHover()
        alert.runModal()
        quit()
    }
    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window, !closing else { return }
        NSApp.setActivationPolicy(.accessory)
    }
    @objc func show(){
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if window.isVisible || window.isMiniaturized { show() } else { overview() }
        return false
    }
    @objc func overview() {
        show()
        panel.go(AppPreferences.startPage)
    }
    @objc func preferences() {
        show()
        panel.go(AppPreferences.settingsPage)
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        panel?.refreshLoginItem()
    }
    @objc func authorize(){
        if AXIsProcessTrusted() {
            let alert=NSAlert()
            alert.messageText=tr("已获辅助功能权限","Accessibility access granted")
            alert.informativeText=tr("在手机列表点选聊天即可切换 Mac 窗口。发送前请保持电脑输入框为空。","Select a chat on your phone to switch windows on your Mac. Clear the Mac input field before sending.")
            alert.enableButtonHover()
            alert.runModal()
        } else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
    }
    @objc func quit(){NSApp.terminate(nil)}
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        if token.isEmpty || closing {return .terminateNow}
        closing=true
        call("shutdown",[:]){_ in}
        DispatchQueue.main.asyncAfter(deadline:.now()+4){NSApp.reply(toApplicationShouldTerminate:true)}
        return .terminateLater
    }
}

@main enum Entry {
    static func main(){
        if CommandLine.arguments.contains("--offline-voice") || CommandLine.arguments.contains("--update-web"){
            exit(runManager())
        }
        let app=NSApplication.shared
        let delegate=Menu()
        app.setActivationPolicy(AppPreferences.showAtLaunch ? .regular : .accessory)
        app.delegate=delegate
        withExtendedLifetime(delegate){app.run()}
    }
}
