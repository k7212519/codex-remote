import AppKit
import CoreImage

private final class TopDocument:NSView { override var isFlipped:Bool{true} }
private final class ActionButton:NSButton {
    override func hitTest(_ point:NSPoint)->NSView?{super.hitTest(point) == nil ? nil : self}
    var handler:()->Void = {}
    @objc func invoke(){handler()}
    convenience init(_ title:String,primary:Bool=false,_ action:@escaping ()->Void) {
        self.init(title:title,target:nil,action:#selector(invoke))
        target=self
        handler=action
        bezelStyle = .rounded
        controlSize = .large
        if primary {bezelColor = .controlAccentColor}
        setContentHuggingPriority(.required,for:.horizontal)
    }
}

private func label(_ text:String,_ size:CGFloat=14,_ weight:NSFont.Weight = .regular,_ color:NSColor = .labelColor)->NSTextField {
    let field=NSTextField(labelWithString:text)
    field.font = .systemFont(ofSize:size,weight:weight)
    field.textColor=color
    field.lineBreakMode = .byTruncatingTail
    field.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
    return field
}
// Render the system symbol at the display's native scale, without a bitmap badge.
private final class SidebarButton: NSButton {
    private let glyph = NSImageView()
    private let caption: NSTextField
    private let activate: () -> Void
    private var tracking: NSTrackingArea?
    private var hovering = false { didSet { needsDisplay = true } }
    private var selected = false

    init(_ title: String, symbol: String, size: CGFloat, action: @escaping () -> Void) {
        caption = label(title, 14, .regular)
        activate = action
        super.init(frame: .zero)
        self.title = ""
        isBordered = false
        target = self
        self.action = #selector(invoke)
        setAccessibilityLabel(title)
        glyph.identifier = NSUserInterfaceItemIdentifier("sidebarSymbol")
        glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        glyph.symbolConfiguration = .init(pointSize: size, weight: .medium)
        glyph.imageScaling = .scaleProportionallyDown
        addSubview(glyph)
        addSubview(caption)
    }

    required init?(coder: NSCoder) { fatalError() }
    @objc private func invoke() { activate() }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func layout() {
        super.layout()
        glyph.frame = NSRect(x: 10, y: bounds.midY - 13, width: 26, height: 26)
        let height = ceil(caption.intrinsicContentSize.height)
        caption.frame = NSRect(x: 44, y: round(bounds.midY - height/2),
                               width: max(0, bounds.width - 52), height: height)
    }
    func select(_ value: Bool) {
        selected = value
        setAccessibilitySelected(value)
        glyph.contentTintColor = value ? .controlAccentColor : .labelColor.withAlphaComponent(0.78)
        caption.font = .systemFont(ofSize: 14, weight: value ? .semibold : .regular)
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func draw(_ dirtyRect: NSRect) {
        guard selected || hovering || isHighlighted else { return }
        let tint: NSColor = selected ? .controlAccentColor : .labelColor
        tint.withAlphaComponent(isHighlighted ? 0.24 : selected ? 0.16 : 0.06).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.midY, yRadius: bounds.midY).fill()
    }
}

private func row(_ views:NSView...)->NSStackView {
    let stack=NSStackView(views:views)
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing=10
    return stack
}
private func box(_ views:[NSView],_ padding:CGFloat=18)->NSStackView {
    let stack=NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing=14
    stack.edgeInsets=NSEdgeInsets(top:padding,left:padding,bottom:padding,right:padding)
    for view in views {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo:stack.widthAnchor,constant: -2*padding).isActive=true
    }
    if padding>0 {
        stack.wantsLayer=true
        stack.layer?.cornerRadius=16
        stack.layer?.backgroundColor=NSColor.controlBackgroundColor.cgColor
    }
    return stack
}
private func hint(_ text:String)->NSTextField {
    let f=NSTextField(wrappingLabelWithString:text)
    f.font = .systemFont(ofSize:12.5)
    f.textColor = .secondaryLabelColor
    return f
}
private func symbol(_ name:String,_ color:NSColor)->NSImageView {
    let v=NSImageView()
    v.image=NSImage(systemSymbolName:name,accessibilityDescription:nil)
    v.contentTintColor = .white
    v.wantsLayer=true
    v.layer?.backgroundColor=color.cgColor
    v.layer?.cornerRadius=7
    v.widthAnchor.constraint(equalToConstant:26).isActive=true
    v.heightAnchor.constraint(equalToConstant:26).isActive=true
    return v
}
private func qr(_ message:String,_ size:CGFloat)->NSImageView {
    let filter=CIFilter(name:"CIQRCodeGenerator")!
    filter.setValue(Data(message.utf8),forKey:"inputMessage")
    let image=filter.outputImage!.transformed(by:CGAffineTransform(scaleX:10,y:10))
    let rep=NSCIImageRep(ciImage:image)
    let result=NSImage(size:rep.size)
    result.addRepresentation(rep)
    let view=NSImageView(image:result)
    view.imageScaling = .scaleProportionallyUpOrDown
    view.widthAnchor.constraint(equalToConstant:size).isActive=true
    view.heightAnchor.constraint(equalToConstant:size).isActive=true
    return view
}

final class Settings:NSView {
    weak var owner:Menu?
    override var isFlipped:Bool{true}
    private let document=TopDocument(),scroll=NSScrollView(), side=NSVisualEffectView()
    private let title=label("远程连接",22,.semibold),state=label("",12,.medium)
    private let notice=label("",12,.medium,.systemRed)
    private let footer=label("",12,.medium,.secondaryLabelColor)
    private let timerText=label("",12,.regular,.secondaryLabelColor)
    private let names=["远程连接","配对设备","局域网","访问密码","网页 HTTPS","账号与唤醒"]
    private var buttons=[SidebarButton]()
    private var fields=[String:NSTextField]()
    private let hosts=NSPopUpButton()
    private var hostValues=[String]()
    private var page=0, busy=false, fetching=false, advanced=false
    private var status=Object(), expiry=Date.distantPast,pin="",nativeCode=""
    private var gateway:Object{status["gateway"] as? Object ?? [:]}
    private var running:Bool{gateway["running"] as? Bool == true}
    private var password:Bool{status["passwordEnabled"] as? Bool == true}
    private let all=NSButton(checkboxWithTitle:"允许选择全部聊天",target:nil,action:nil)
    private let requirePassword=NSButton(checkboxWithTitle:"配对后还需密码登录",target:nil,action:nil)
    private let tls=NSButton(checkboxWithTitle:"使用 HTTPS",target:nil,action:nil)
    private var card:NSStackView?
    private var sideWidth:CGFloat{max(187,min(234,bounds.width*0.25))}
    override init(frame:NSRect){
        super.init(frame:frame)
        side.material = .sidebar
        side.blendingMode = .withinWindow
        side.state = .active
        scroll.documentView=document
        scroll.drawsBackground=false
        scroll.hasVerticalScroller=true
        scroll.autohidesScrollers=true
        [side,title,state,notice,scroll,footer].forEach{addSubview($0)}
        let logo=NSImageView()
        // The panel is created before the manager changes its working directory.
        logo.image = Bundle.main.url(forResource:"AppIcon",withExtension:"icns")
            .flatMap { NSImage(contentsOf:$0) } ?? NSApp.applicationIconImage
        logo.identifier = NSUserInterfaceItemIdentifier("sidebarAppIcon")
        logo.imageScaling = .scaleProportionallyUpOrDown
        let brand=label("Codex Remote",15,.semibold)
        // NSVisualEffectView has a bottom-left origin.
        func place(_ v:NSView,_ x:CGFloat,_ top:CGFloat,_ w:CGFloat,_ h:CGFloat){
            v.frame=NSRect(x:x,y:side.bounds.height-top-h,width:w,height:h)
            v.autoresizingMask=[.minYMargin]
            side.addSubview(v)
        }
        side.frame=NSRect(x:0,y:0,width:sideWidth,height:bounds.height)
        place(logo,17,40,44,44)
        let nameHeight=ceil(brand.intrinsicContentSize.height)
        let nameX=logo.frame.maxX+4
        place(brand,nameX,round(62-nameHeight/2),sideWidth-nameX-12,nameHeight)
        brand.autoresizingMask=[.minYMargin,.width]
        place(label("连接",12,.medium,.secondaryLabelColor),23,103,120,19)
        place(label("网络与安全",12,.medium,.secondaryLabelColor),23,257,130,19)
        let icons: [(String, CGFloat)] = [
            ("antenna.radiowaves.left.and.right", 17), ("macbook.and.iphone", 15),
            ("wifi", 16), ("key", 16), ("checkmark.shield", 17), ("person.2", 15)
        ]
        for i in names.indices {
            let y: CGFloat = [124,166,280,322,364,208][i]
            let button = SidebarButton(names[i], symbol: icons[i].0, size: icons[i].1) { [weak self] in self?.go(i) }
            place(button, 12, y, sideWidth-24, 40)
            button.autoresizingMask = [.minYMargin,.width]
            buttons.append(button)
        }
        for check in [all,tls,requirePassword]{check.target=self;check.action=#selector(toggle)}
        state.alignment = .right
        footer.maximumNumberOfLines=2
        footer.cell?.wraps=true
        Timer.scheduledTimer(withTimeInterval:1,repeats:true){[weak self] _ in self?.tick()}
    }
    required init?(coder:NSCoder){fatalError()}
    override func layout(){
        super.layout()
        let w=sideWidth,x=w+24
        side.frame=NSRect(x:0,y:0,width:w,height:bounds.height)
        footer.frame=NSRect(x:23,y:bounds.height-61,width:w-35,height:44)
        title.frame=NSRect(x:x,y:38,width:220,height:32)
        state.frame=NSRect(x:bounds.width-170,y:43,width:141,height:24)
        notice.frame=NSRect(x:x,y:70,width:bounds.width-x-18,height:20)
        scroll.frame=NSRect(x:x,y:94,width:bounds.width-x-18,height:bounds.height-104)
        if let card {
            let width=scroll.contentSize.width-8
            card.setFrameSize(NSSize(width:width,height:card.frame.height))
            card.layoutSubtreeIfNeeded()
            card.setFrameSize(NSSize(width:width,height:card.fittingSize.height+4))
            document.setFrameSize(NSSize(width:width,height:max(scroll.contentSize.height,card.frame.height)))
        }
    }
    override func viewDidChangeEffectiveAppearance(){
        super.viewDidChangeEffectiveAppearance()
        if !buttons.isEmpty {render()}
    }
    @objc private func toggle(){render()}
    func go(_ n:Int){
        if page != n {fields.removeAll();advanced=false;document.scroll(.zero)}
        page=n;notice.stringValue=""
        if n == 5 { accounts() }
        configure()
        render()
    }
    private func configure(){
        let c=status["config"] as? Object ?? [:],t=status["webTls"] as? Object ?? [:]
        all.state=c["allowSelectedChats"] as? Bool == false ? .off:.on
        requirePassword.state=password ? .on:.off
        tls.state=t["enabled"] as? Bool == true ? .on:.off
        updateHosts(c["host"] as? String)
    }
    private func updateHosts(_ current:String?){
        let addresses=status["addresses"] as? [Object] ?? []
        hosts.removeAllItems()
        hostValues=addresses.compactMap{$0["address"] as? String}
        for a in addresses {hosts.addItem(withTitle:"\(a["name"] ?? "") · \(a["address"] ?? "")")}
        if let current,let n=hostValues.firstIndex(of:current){hosts.selectItem(at:n)}
    }
    private func desktopState(_ gateway:Object) -> String {
        guard gateway["running"] as? Bool == true else { return "服务已停止" }
        let chats = gateway["chats"] as? [Object] ?? []
        if chats.contains(where: { $0["appServer"] as? Bool == true }) { return "已直连 Codex 运行时" }
        if chats.contains(where: { $0["macRun"] as? Bool == true }) { return "Mac 正在实时执行手机任务" }
        if chats.contains(where: { $0["ready"] as? Bool == true }) { return "桌面会话已就绪" }
        if chats.contains(where: { $0["windowLinked"] as? Bool == true }) { return "正在同步桌面窗口" }
        return "尚未连接实时桌面会话"
    }
    private struct DeviceState: Equatable {
        let id, name: String
        let online: Bool
        let minute: Int
        init(_ device:Object) {
            id = device["id"] as? String ?? ""
            name = device["name"] as? String ?? ""
            online = device["recentlyOnline"] as? Bool == true
            minute = Int(((device["lastSeen"] ?? device["createdAt"]) as? Double ?? 0) / 60000)
        }
    }
    private func devices(_ gateway:Object) -> [DeviceState] {
        (gateway["devices"] as? [Object] ?? []).map(DeviceState.init)
    }
    func refresh(_ reset:Bool=false){
        guard !fetching,!busy else{return}
        if page == 5 && (Date() >= nextAccountRefresh || accountData["loggingIn"] as? Bool == true || accountData["running"] is String) { accounts() }
        fetching=true
        owner?.call("status"){[weak self] data in
            guard let self else{return}
            self.fetching=false
            if let error=data["error"] as? String{self.notice.stringValue=error;return}
            let first=self.status.isEmpty
            let changed=self.running != ((data["gateway"] as? Object)?["running"] as? Bool == true)
            let next=data["gateway"] as? Object ?? [:]
            let redraw=next["webAddress"] as? String != self.gateway["webAddress"] as? String
                || (self.page == 1 && (self.devices(next) != self.devices(self.gateway) || self.desktopState(next) != self.desktopState(self.gateway)))
                || (next["pinAvailable"] as? Bool != true && (!self.pin.isEmpty || !self.nativeCode.isEmpty))
            self.status=data
            if first || reset {self.fields.removeAll();self.configure()}
            if !self.running || self.gateway["pinAvailable"] as? Bool != true {self.pin="";self.nativeCode=""}
            if first || reset || changed || redraw {self.render()}
        }
    }
    private func submit(_ route:String,_ values:Object,_ done:((Object)->Void)?=nil){
        guard !busy else{return}
        busy=true;notice.stringValue=""
        owner?.call(route,values){[weak self] reply in
            guard let self else{return}
            self.busy=false
            if let error=reply["error"] as? String {self.notice.stringValue=error;return}
            self.pin="";self.nativeCode=""
            done?(reply)
            self.refresh(true)
        }
    }
    private func tick(){
        let seconds=Int(ceil(expiry.timeIntervalSinceNow))
        if seconds<=0 && (!pin.isEmpty || !nativeCode.isEmpty){pin="";nativeCode="";render()}
        timerText.stringValue=seconds>0 ? "有效期剩余 \(seconds) 秒" : ""
    }
    private func pair(_ config:Object?=nil,native:Bool=false){
        var body:Object=["mode":"existing","rotate":true,"apply":config != nil]
        body["config"]=config
        submit("pairing",body){[weak self] result in
            guard let self else{return}
            let formatter=ISO8601DateFormatter()
            formatter.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
            let date=result["expiresAt"] as? String ?? ""
            self.expiry=formatter.date(from:date) ?? ISO8601DateFormatter().date(from:date) ?? .distantPast
            if native{
                var r=result;r.removeValue(forKey:"pin")
                if let bytes=try? JSONSerialization.data(withJSONObject:r){self.nativeCode=String(decoding:bytes,as:UTF8.self)}
            }else{self.pin=result["pin"] as? String ?? "";self.page=0}
            self.tick()
        }
    }
    private func field(_ key:String,_ name:String,_ value:String="",_ placeholder:String="",choose:Bool=false)->NSView{
        let f=fields[key] ?? (key.hasPrefix("password") ? NSSecureTextField():NSTextField())
        if fields[key]==nil{fields[key]=f;f.stringValue=value}
        f.placeholderString=placeholder
        f.controlSize = .large
        f.lineBreakMode = .byTruncatingMiddle
        f.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        f.setContentHuggingPriority(.defaultLow,for:.horizontal)
        f.setAccessibilityLabel(name)
        let l=label(name,13)
        l.widthAnchor.constraint(equalToConstant:90).isActive=true
        let line=row(l,f)
        if choose{line.addArrangedSubview(ActionButton("选择…"){[weak self] in
            guard let window=self?.window else{return}
            let p=NSOpenPanel()
            p.beginSheetModal(for:window){if $0 == .OK{f.stringValue=p.url?.path ?? ""}}
        })}
        return line
    }
    private func value(_ key:String)->String{fields[key]?.stringValue ?? ""}
    private func apply(){
        guard hostValues.indices.contains(hosts.indexOfSelectedItem) else{notice.stringValue="请选择局域网网卡";return}
        let c=status["config"] as? Object ?? [:]
        let ids=fields["ids"]?.stringValue.split(whereSeparator:{$0.isWhitespace}).map{["id":String($0)]} ?? c["threads"] as? [[String:String]] ?? []
        let cfg:Object=["mode":"existing","host":hostValues[hosts.indexOfSelectedItem],"webPort":Int(value("webPort")) ?? 0,"port":fields["port"].map{Int($0.stringValue) ?? 0} ?? c["port"] as? Int ?? 9443,"name":fields["name"]?.stringValue ?? c["name"] as? String ?? "Mac","codexBinary":fields["binary"]?.stringValue ?? c["codexBinary"] as? String ?? "","allowSelectedChats":all.state == .on,"threads":all.state == .on ? []:ids]
        pair(cfg)
    }

    // Keep account responses separate from gateway status and pairing data.
    private var nextAccountRefresh = Date.distantPast
    private var accountData = Object()
    private var accountRequest = false
    private var loginURL: URL?
    private func accounts(_ action:String = "list", _ body:Object = [:]) {
        guard !accountRequest, let owner else { return }
        accountRequest = true
        nextAccountRefresh = Date().addingTimeInterval(10)
        var input = body
        input["action"] = action
        if action != "list" { notice.stringValue = "" }
        owner.call("accounts",input) { [weak self] data in
            guard let self else { return }
            self.accountRequest = false
            if let error = data["error"] as? String {
                if self.page == 5 { self.notice.stringValue = error }
                return
            }
            if action == "login" {
                guard let raw = data["authUrl"] as? String, let url = URL(string:raw),
                      url.scheme == "https", url.host == "auth.openai.com", NSWorkspace.shared.open(url)
                else {
                    self.accounts("cancel")
                    self.notice.stringValue = "无法打开登录页面，请检查默认浏览器"
                    return
                }
                self.loginURL = url
                self.accounts()
                return
            }
            guard !NSDictionary(dictionary:self.accountData).isEqual(to:data) else { return }
            if data["loggingIn"] as? Bool != true { self.loginURL = nil }
            self.accountData = data
            if self.page == 5 { self.render() }
        }
    }

    private func confirmAccount(_ title:String, _ detail:String, _ action:String, _ id:String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle:"确认")
        alert.addButton(withTitle:"取消")
        alert.beginSheetModal(for:window) { [weak self] result in
            if result == .alertFirstButtonReturn { self?.accounts(action,["id":id]) }
        }
    }

    private func schedule(_ account:Object) {
        guard let window, let id = account["id"] as? String else { return }
        let editor = WakeEditor(account["schedule"] as? Object ?? [:])
        let alert = NSAlert()
        alert.messageText = "定时唤醒"
        alert.informativeText = "\(account["label"] ?? "")\n按 Mac 本地时间执行。每次都会向模型发送简短请求并消耗额度，应用退出后暂停。"
        alert.accessoryView = editor
        alert.addButton(withTitle:"保存计划")
        alert.addButton(withTitle:"取消")
        alert.beginSheetModal(for:window) { [weak self] result in
            if result == .alertFirstButtonReturn {
                self?.accounts("schedule",["id":id,"schedule":editor.value()])
            }
        }
    }

    private func accountViews() -> [NSView] {
        let rows = accountData["rows"] as? [Object] ?? []
        let login = accountData["loggingIn"] as? Bool == true
        let running = accountData["running"] as? String
        let current = accountData["current"] as? String
        let warning = accountData["warning"] as? String
        let add = ActionButton(login ? "取消登录" : "添加账号…",primary:!login) { [weak self] in
            self?.accounts(login ? "cancel" : "login")
        }
        let save = ActionButton("保存当前账号") { [weak self] in self?.accounts("save") }
        save.isEnabled = current != nil && running == nil && !login
        add.isEnabled = running == nil
        var intro = [NSView]()
        intro.append(label("Codex 默认登录",16,.semibold))
        intro.append(hint(warning ?? current ?? "未检测到本机 ChatGPT 登录"))
        intro.append(row(add,save,NSView()))
        if login {
            intro.append(hint("请在浏览器选择账号。也可以复制链接至无痕窗口登录，请勿分享链接。"))
            if let url = loginURL {
                intro.append(row(ActionButton("复制登录链接") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(url.absoluteString,forType:.string)
                    pasteboard.setData(Data(),forType:NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
                    let count = pasteboard.changeCount
                    DispatchQueue.main.asyncAfter(deadline:.now()+60) {
                        if pasteboard.changeCount == count { pasteboard.clearContents() }
                    }
                }, NSView()))
            }
        }
        else if let message = accountData["message"] as? String, !message.isEmpty {
            intro.append(hint(message))
        }
        var content:[NSView] = [box(intro),label("已保存的账号 · \(rows.count)",16,.semibold)]
        func date(_ time:Any?) -> String {
            guard let seconds = time as? Double else { return "" }
            return DateFormatter.localizedString(from:Date(timeIntervalSince1970:seconds),dateStyle:.short,timeStyle:.short)
        }
        for account in rows {
            guard let id = account["id"] as? String, let name = account["label"] as? String else { continue }
            let active = account["active"] as? Bool == true
            let replace = active && account["pending"] as? Bool == true
            let use = ActionButton(replace ? "应用新登录" : active ? "当前账号" : "切换") { [weak self] in
                self?.confirmAccount("切换到 \(name)？","会保存原账号并更新本机 Codex 默认登录。请先完成进行中的任务。已有桌面会话可能仍使用原账号，请核对并按需重开桌面应用。","switch",id)
            }
            use.isEnabled = (!active || replace) && !login && running == nil && warning == nil
            let remove = ActionButton("移除") { [weak self] in
                self?.confirmAccount("移除 \(name)？","将删除本机保存的登录副本和唤醒计划，保留 Codex 默认登录。","remove",id)
            }
            let wake = ActionButton("立即唤醒") { [weak self] in
                self?.confirmAccount("唤醒 \(name)？","将向模型发送一次简短请求，可能消耗额度。不会切换默认账号。","wake",id)
            }
            remove.isEnabled = running == nil && !login
            wake.isEnabled = running == nil && !login
            let plan = ActionButton("定时唤醒…") { [weak self] in self?.schedule(account) }
            plan.isEnabled = !login
            let title = label(name,14,.semibold)
            title.toolTip = name
            var details:[NSView] = [row(title,use), row(plan,wake,NSView(),remove)]
            if let schedule = account["schedule"] as? Object {
                details.append(hint("\(WakeEditor.summary(schedule))   ·   下次 \(date(account["next"]))"))
            } else { details.append(hint("未开启定时唤醒")) }
            if running == id { details.append(hint("正在唤醒…")) }
            else if let result = account["result"] as? String { details.append(hint("上次 \(date(account["last"]))   ·   \(result)")) }
            content.append(box(details))
        }
        content.append(hint("已保存账号的凭据由 macOS 钥匙串保管。Codex 默认登录仍由桌面客户端管理。唤醒使用独立的临时会话，可能消耗额度。关闭设置窗口后仍按计划执行，退出应用后暂停。"))
        return content
    }

    private func render(){
        let devices=gateway["devices"] as? [Object] ?? []
        title.stringValue=names[page]
        state.stringValue=running ? "●  服务运行中":"●  服务未开启"
        state.textColor=running ? .systemGreen:.secondaryLabelColor
        for (i, button) in buttons.enumerated() { button.select(i == page) }
        let c=status["config"] as? Object ?? [:], t=status["webTls"] as? Object ?? [:]
        footer.stringValue="\(c["name"] ?? "我的 Mac")\nCodex Remote \(status["version"] ?? "")"
        let useTLS=t["enabled"] as? Bool == true
        let heading:(String)->NSTextField={label($0,16,.semibold)}
        var content=[NSView]()
        switch page{
        case 5:
            state.stringValue = "仅限本机"
            state.textColor = .secondaryLabelColor
            content = accountViews()
        case 0:
            if running,let address=gateway["webAddress"] as? String{
                var intro:[NSView]=[heading("连接手机"),hint("用手机相机扫描二维码，\n在浏览器中输入一次性配对码。")]
                if !pin.isEmpty{
                    let code=label(pin,25,.bold,.systemBlue)
                    code.font = .monospacedDigitSystemFont(ofSize:25,weight:.bold)
                    code.isSelectable=true
                    intro += [code,timerText]
                }
                intro.append(row(ActionButton("生成配对码",primary:true){[weak self] in self?.pair()},NSView()))
                let pad=box([qr(address,144)],10)
                pad.layer?.backgroundColor=NSColor.white.cgColor
                let info=box(intro,0)
                let pair=box([row(info,pad)],21)
                info.widthAnchor.constraint(equalTo:pair.widthAnchor,constant: -216).isActive=true
                pair.layer?.backgroundColor=NSColor.systemBlue.withAlphaComponent(0.13).cgColor
                let url=label(address,13,.medium)
                url.isSelectable=true
                content=[pair,heading("连接信息"),box([
                    row(label("网页地址"),NSView(),url,ActionButton("复制"){NSPasteboard.general.clearContents();NSPasteboard.general.setString(address,forType:.string)}),
                    row(label("访问密码"),NSView(),ActionButton(password ? "已开启  ›":"未开启  ›"){[weak self] in self?.go(3)}),
                    row(label("网页协议"),NSView(),ActionButton(useTLS ? "HTTPS  ›":"HTTP  ›"){[weak self] in self?.go(4)})]),
                    row(hint("关闭窗口后，服务仍在菜单栏运行。"),NSView(),ActionButton("停止服务"){[weak self] in self?.submit("stop",[:])})]
            }else{
                let icon=NSImageView()
                icon.image=NSImage(contentsOfFile:"mac/settings/brand.svg")
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.heightAnchor.constraint(equalToConstant:76).isActive=true
                let h=heading("远程连接未开启"),p=hint("选择 Mac 的网络接口，即可连接手机。")
                h.alignment = .center;p.alignment = .center
                let button=ActionButton("前往局域网设置",primary:true){[weak self] in self?.go(2)}
                let l=NSView(),r=NSView()
                let actions=row(l,button,r)
                l.widthAnchor.constraint(equalTo:r.widthAnchor).isActive=true
                content=[box([icon,h,p,actions],48)]
            }
        case 1:
            var rows=[NSView]()
            for d in devices{
                let key=d["id"] as? String ?? ""
                let online=d["recentlyOnline"] as? Bool == true
                let date=(d["lastSeen"] ?? d["createdAt"]) as? Double ?? 0
                let when=DateFormatter.localizedString(from:Date(timeIntervalSince1970:date/1000),dateStyle:.short,timeStyle:.short)
                let device=box([label(d["name"] as? String ?? "设备"),hint(when)],0)
                rows.append(row(symbol("iphone",.systemPurple),device,label(online ? "在线":"离线",12,.medium,online ? .systemGreen:.secondaryLabelColor),ActionButton("撤销"){[weak self] in self?.submit("revoke",["id":key])}))
            }
            if rows.isEmpty{rows.append(hint(running ? "暂无已配对设备":"开启服务后可管理已配对设备"))}
            content=[heading("已配对设备 · \(devices.count)"),box(rows),hint("撤销授权后，该设备必须重新配对才能访问这台 Mac。"),heading("桌面会话"),box([label(desktopState(gateway))])]
        case 2:
            var rows:[NSView]=[row(label("网卡"),hosts,ActionButton("刷新"){[weak self] in self?.updateHosts(nil)}),field("webPort","网页端口",String(c["webPort"] as? Int ?? 47832)),row(ActionButton(advanced ? "▾ 高级设置":"▸ 高级设置"){[weak self] in self?.advanced.toggle();self?.render()},NSView())]
            if advanced{
                rows += [field("port","网关端口",String(c["port"] as? Int ?? 9443)),field("name","电脑名称",c["name"] as? String ?? "Mac"),field("binary","Codex 路径",c["codexBinary"] as? String ?? "","自动检测"),all]
                if all.state == .off {rows.append(field("ids","授权聊天 ID",(c["threads"] as? [Object] ?? []).compactMap{$0["id"] as? String}.joined(separator:" "),"用空格分隔"))}
                if running{rows.append(row(ActionButton("显示原生客户端配对码"){[weak self] in self?.pair(native:true)},NSView()))}
                if !nativeCode.isEmpty{rows.append(row(qr(nativeCode,224),timerText))}
            }
            rows.append(hint("启动时会尝试恢复上次使用的地址。HTTP 会明文传输数据，请仅在可信的私人网络中使用。"))
            rows.append(row(ActionButton(running ? "应用设置并生成新码":"启用局域网访问",primary:true){[weak self] in self?.apply()},NSView()))
            content=[row(symbol("wifi",.systemTeal),heading("网络接口"),NSView()),hint("选择手机所在网络的 Wi-Fi 或以太网地址。"),box(rows)]
        case 3:
            var rows:[NSView]=[requirePassword,hint(password ? "已开启 · 更改密码后所有浏览器需要重新登录。":"未开启 · 当前仅需设备配对。")]
            if requirePassword.state == .on{
                rows += [field("password","访问密码","","至少 12 个字符"),field("password2","确认密码","","再次输入"),field("origin","公网地址",status["publicOrigin"] as? String ?? "","可选，填写 HTTP 或 HTTPS 地址"),hint("保存会重启服务。HTTP 会明文传输密码。请勿直接映射局域网或管理端口。")]
            }
            if password || requirePassword.state == .on{
                rows.append(row(ActionButton(requirePassword.state == .off ? "确认关闭访问密码":"保存访问密码",primary:true){[weak self] in
                    guard let self else{return}
                    if self.requirePassword.state == .off{self.submit("password",["action":"disable"]);return}
                    guard self.value("password")==self.value("password2") else{self.notice.stringValue="两次输入的密码不一致";return}
                    self.submit("password",["action":"set","password":self.value("password"),"origin":self.value("origin")])
                },NSView()))
            }
            content=[row(symbol("lock.fill",.systemOrange),heading("二次验证"),NSView()),hint("开启后，已配对的设备也需要密码才能访问聊天。"),box(rows)]
        default:
            var rows:[NSView]=[tls,hint(useTLS ? "当前使用 HTTPS · 证书由你自行管理":"当前使用 HTTP · 密码、配对凭据及聊天内容会明文传输。")]
            if tls.state == .on{
                rows += [field("cert","PEM 证书链",t["cert"] as? String ?? "",choose:true),field("key","PEM 私钥",t["key"] as? String ?? "",choose:true),field("domain","证书域名",t["domain"] as? String ?? "","可选，不含协议或端口")]
                if let cert=gateway["webFingerprint"] as? String{let detail=hint("SHA-256  "+cert);detail.isSelectable=true;rows.append(detail)}
            }
            rows.append(row(ActionButton("应用网页协议",primary:true){[weak self] in
                guard let self else{return}
                self.submit("web-tls",["enabled":self.tls.state == .on,"cert":self.value("cert"),"key":self.value("key"),"domain":self.value("domain")])
            },NSView()))
            content=[row(symbol("shield.fill",.systemGreen),heading("网页协议"),NSView()),hint("更换协议或域名后，请用新地址重新配对。"),box(rows)]
        }
        let view=box(content,0)
        card?.removeFromSuperview()
        document.addSubview(view)
        card=view
        needsLayout=true
        layoutSubtreeIfNeeded()
        if page != 5 && page != 1 { document.scroll(.zero) }
    }
}

final class WakeEditor: NSView {
    let mode = NSPopUpButton(), weekday = NSPopUpButton(), hours = NSPopUpButton()
    let time = NSDatePicker()
    private static let days = ["周日","周一","周二","周三","周四","周五","周六"]
    private static let kinds = ["off","daily","weekly","interval"]
    init(_ schedule:Object) {
        super.init(frame:NSRect(x:0,y:0,width:300,height:84))
        mode.addItems(withTitles:["关闭","每天","每周","固定间隔"])
        mode.selectItem(at:Self.kinds.firstIndex(of:schedule["kind"] as? String ?? "") ?? 0)
        weekday.addItems(withTitles:Self.days)
        weekday.selectItem(at:schedule["day"] as? Int ?? 1)
        hours.addItems(withTitles:(1...168).map{"每 \($0) 小时"})
        hours.selectItem(at:(schedule["hours"] as? Int ?? 5)-1)
        time.datePickerElements = .hourMinute
        time.datePickerStyle = .textFieldAndStepper
        let values = (schedule["time"] as? String ?? "08:00").split(separator:":").compactMap{Int($0)}
        if values.count == 2 {
            time.dateValue = Calendar.current.date(bySettingHour:values[0],minute:values[1],second:0,of:Date()) ?? Date()
        }
        mode.frame = NSRect(x:0,y:47,width:300,height:28)
        weekday.frame = NSRect(x:0,y:7,width:112,height:28)
        time.frame = NSRect(x:128,y:9,width:160,height:26)
        hours.frame = NSRect(x:0,y:7,width:300,height:28)
        for v in [mode,weekday,hours,time] { addSubview(v) }
        mode.target = self
        mode.action = #selector(updateMode)
        updateMode()
    }
    required init?(coder:NSCoder) { fatalError() }
    @objc private func updateMode() {
        let i = mode.indexOfSelectedItem
        weekday.isHidden = i != 2
        time.isHidden = i != 1 && i != 2
        time.frame.origin.x = i == 2 ? 128 : 0
        hours.isHidden = i != 3
    }
    func value() -> Any {
        let i = mode.indexOfSelectedItem
        if i == 0 { return NSNull() }
        var record:Object = ["kind":Self.kinds[i]]
        if i == 3 { record["hours"] = hours.indexOfSelectedItem + 1 }
        else {
            let c = Calendar.current.dateComponents([.hour,.minute],from:time.dateValue)
            record["time"] = String(format:"%02d:%02d",c.hour ?? 0,c.minute ?? 0)
            if i == 2 { record["day"] = weekday.indexOfSelectedItem }
        }
        return record
    }
    static func summary(_ schedule:Object) -> String {
        if let h = schedule["hours"] as? Int { return "每 \(h) 小时" }
        let day = schedule["day"] as? Int
        let frequency = day.flatMap { days.indices.contains($0) ? "每" + days[$0] : nil } ?? "每天"
        return frequency + " " + (schedule["time"] as? String ?? "")
    }
}
