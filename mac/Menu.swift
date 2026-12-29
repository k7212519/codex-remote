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
    private let openMainTitle = "打开主界面"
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
        app.addItem(withTitle: "关于 Codex Remote", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: openMainTitle, action: #selector(overview), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 Codex Remote", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "退出 Codex Remote", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu("编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let windows = submenu("窗口")
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windows.addItem(withTitle: "显示主窗口", action: #selector(show), keyEquivalent: "1").target = self
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = connectionSymbol()
        item.button?.toolTip = "Codex Remote"
        let menu = NSMenu()
        let style = NSImage.SymbolConfiguration(pointSize: 15, weight: .bold)
        func addItem(_ title: String, _ icon: String, _ action: Selector, key: String = "") {
            let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            entry.target = self
            entry.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?.withSymbolConfiguration(style)
        }
        addItem(openMainTitle, "dot.radiowaves.left.and.right", #selector(overview), key: ",")
        addItem("以协议直连启动 ChatGPT…", "bolt.horizontal.circle", #selector(directLaunch(_:)))
        addItem("授权窗口辅助同步…", "arrow.triangle.2.circlepath", #selector(authorize))
        menu.addItem(.separator())
        addItem("退出 Codex Remote", "power", #selector(quit), key: "q")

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
        menu.insertItem(.separator(), at: 0)
        menu.delegate = panel
        item.menu = menu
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
            show()
            return
        }
        attempts += 1
        if attempts>75 { fail(); return }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.12){self.connect()}
    }
    func call(_ route:String,_ body:Object? = nil,_ completion:@escaping (Object)->Void) {
        guard !token.isEmpty,let url=URL(string:origin+"/api/"+route) else{completion(["error":"正在连接本机服务"]);return}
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
            let reply = value ?? ["error":"连接服务暂时不可用"]
            if route == "accounts" {
                RunLoop.main.perform(inModes: [.common]) { completion(reply) }
            } else {
                DispatchQueue.main.async { completion(reply) }
            }
        }.resume()
    }
    func fail(){
        let alert=NSAlert()
        alert.messageText="远程连接启动失败"
        alert.informativeText="请检查管理端口或是否已有旧版在运行。"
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
        show()
        return false
    }
    @objc func overview(){show();panel.go(0)}
    @objc func authorize(){
        if AXIsProcessTrusted() {
            let alert=NSAlert()
            alert.messageText="已获辅助功能权限"
            alert.informativeText="在手机列表点选聊天即可切换 Mac 窗口。发送前请保持电脑输入框为空。"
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
        app.setActivationPolicy(.regular)
        app.delegate=delegate
        withExtendedLifetime(delegate){app.run()}
    }
}
