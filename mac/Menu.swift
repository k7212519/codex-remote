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

final class Menu: NSObject, NSApplicationDelegate {
    var item: NSStatusItem!
    var window: NSWindow!
    var panel: Settings!
    var token = ""
    var closing = false
    let session = URLSession(configuration:.ephemeral)
    var origin = ""
    var attempts = 0
    let data = ProcessInfo.processInfo.environment["CODEX_REMOTE_DATA_DIR"].map(URL.init(fileURLWithPath:)) ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CodexRemote")
    func applicationDidFinishLaunching(_ notification: Notification) {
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
        addItem("远程连接设置…", "dot.radiowaves.left.and.right", #selector(overview), key: ",")
        addItem("访问密码…", "lock", #selector(accessSettings))
        addItem("网页 HTTPS…", "checkmark.shield", #selector(webTLS))
        addItem("授权桌面会话同步…", "arrow.triangle.2.circlepath", #selector(authorize))
        menu.addItem(.separator())
        addItem("退出 Codex Remote", "power", #selector(quit), key: "q")
        item.menu = menu
        window = NSWindow(contentRect:NSRect(x:0,y:0,width:890,height:604),styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],backing:.buffered,defer:false)
        window.title = "Codex Remote"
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
        guard !token.isEmpty,let url=URL(string:origin+"/api/"+route) else{return}
        var req=URLRequest(url:url)
        req.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        if let body {
            req.httpMethod="POST"
            req.httpBody=try? JSONSerialization.data(withJSONObject:body)
            req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        }
        session.dataTask(with:req){data,response,error in
            let value=data.flatMap{try? JSONSerialization.jsonObject(with:$0) as? Object}
            DispatchQueue.main.async {completion(value ?? ["error":"连接服务暂时不可用"])}
        }.resume()
    }
    func fail(){
        let alert=NSAlert()
        alert.messageText="远程连接启动失败"
        alert.informativeText="请检查管理端口或是否已有旧版在运行。"
        alert.runModal()
        quit()
    }
    @objc func show(){window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)}
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool{show();return true}
    @objc func overview(){show();panel.go(0)}
    @objc func webTLS(){show();panel.go(4)}
    @objc func accessSettings(){show();panel.go(3)}
    @objc func authorize(){
        if AXIsProcessTrusted() {
            let alert=NSAlert()
            alert.messageText="已获辅助功能权限"
            alert.informativeText="在手机列表点选聊天即可切换 Mac 窗口。发送前请保持电脑输入框为空。"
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
        app.setActivationPolicy(.accessory)
        app.delegate=delegate
        withExtendedLifetime(delegate){app.run()}
    }
}
