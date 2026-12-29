import AppKit
import CoreImage

// Draw above the native bezel without changing the control's hit area, focus
// ring or action. The two account tabs divide the control into equal segments.
private final class ButtonHover: NSView {
    private var enabledObservation: NSKeyValueObservation?
    private var hoveredSegment: Int? {
        didSet { if hoveredSegment != oldValue { needsDisplay = true } }
    }
    private var count: Int { (superview as? NSSegmentedControl)?.segmentCount ?? 1 }

    init(_ control: NSControl) {
        super.init(frame:control.bounds)
        autoresizingMask = [.width, .height]
        identifier = NSUserInterfaceItemIdentifier("buttonHover")
        setAccessibilityElement(false)
        control.addSubview(self)
        var options: NSTrackingArea.Options = [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited]
        if count > 1 { options.insert(.mouseMoved) }
        addTrackingArea(NSTrackingArea(rect:.zero,options:options,owner:self))
        enabledObservation = control.observe(\.isEnabled) { [weak self] _,_ in self?.needsDisplay = true }
    }
    required init?(coder:NSCoder) { fatalError() }
    override func hitTest(_ point:NSPoint) -> NSView? { nil }
    override func mouseEntered(with event:NSEvent) { mouseMoved(with:event) }
    override func mouseExited(with event:NSEvent) { hoveredSegment = nil }
    override func mouseMoved(with event:NSEvent) {
        let point = convert(event.locationInWindow,from:nil)
        hoveredSegment = bounds.contains(point) ? Int(point.x * CGFloat(count) / bounds.width) : nil
    }
    override func draw(_ dirtyRect:NSRect) {
        guard let index = hoveredSegment, let control = superview as? NSControl, control.isEnabled else { return }
        let width = bounds.width / CGFloat(count)
        let rect = NSRect(x:CGFloat(index)*width,y:0,width:width,height:bounds.height)
        let primary = (control as? NSButton)?.bezelColor != nil || window?.defaultButtonCell === control.cell
        let tint: NSColor = primary ? .white : .controlAccentColor
        tint.withAlphaComponent(primary ? 0.18 : 0.13).setFill()
        let radius = (control as? NSButton)?.isBordered == false ? 5 : rect.height / 2
        NSBezierPath(roundedRect:rect,xRadius:radius,yRadius:radius).fill()
    }
}

extension NSAlert {
    func enableButtonHover() {
        layout()
        for button in buttons { _ = ButtonHover(button) }
    }
}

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
        _ = ButtonHover(self)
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
// Keep navigation and content symbols on the same monochrome type scale.
private let symbolTint = NSColor.labelColor.withAlphaComponent(0.78)
private func settingsSymbol(_ name: String, size: CGFloat) -> NSImageView {
    let glyph = NSImageView()
    glyph.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    glyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium).applying(.preferringMonochrome())
    glyph.imageScaling = .scaleProportionallyDown
    glyph.contentTintColor = symbolTint
    return glyph
}

private final class SidebarButton: NSButton {
    private let glyph: NSImageView
    private let caption: NSTextField
    private let activate: () -> Void
    private var tracking: NSTrackingArea?
    private var hovering = false { didSet { needsDisplay = true } }
    private var selected = false

    init(_ title: String, symbol: String, size: CGFloat, action: @escaping () -> Void) {
        glyph = settingsSymbol(symbol, size: size)
        caption = label(title, 14, .regular)
        activate = action
        super.init(frame: .zero)
        self.title = ""
        isBordered = false
        target = self
        self.action = #selector(invoke)
        setAccessibilityLabel(title)
        glyph.identifier = NSUserInterfaceItemIdentifier("sidebarSymbol")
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
        glyph.contentTintColor = value ? .controlAccentColor : symbolTint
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
        let tint = NSColor.controlAccentColor
        tint.withAlphaComponent(isHighlighted ? 0.29 : selected ? (hovering ? 0.23 : 0.16) : 0.11).setFill()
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
private func contentSymbol(_ name: String, size: CGFloat) -> NSImageView {
    let glyph = settingsSymbol(name, size: size)
    glyph.identifier = NSUserInterfaceItemIdentifier("contentSymbol")
    glyph.widthAnchor.constraint(equalToConstant: 26).isActive = true
    glyph.heightAnchor.constraint(equalToConstant: 26).isActive = true
    return glyph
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

// A missing window and a reported 0% have different meanings, regardless of plan.
private struct QuotaSnapshot {
    struct Window {
        let title: String
        let remaining: Double
        let reset: Date?
    }
    let windows: [Window]
    let error: String?
    let message: String

    init(_ data: Object? = nil, cached: QuotaSnapshot? = nil) {
        error = data?["error"] as? String
        if error != nil {
            windows = cached?.windows ?? []
            message = "读取失败"
        } else {
            windows = [("fiveHour","5 小时"),("weekly","周")].compactMap { key,title in
                guard let entry = data?[key] as? Object,
                      let remaining = entry["remainingPercent"] as? Double else { return nil }
                let reset = (entry["resetsAt"] as? Double).map { Date(timeIntervalSince1970:$0) }
                return Window(title:title,remaining:remaining,reset:reset)
            }
            message = data == nil ? "等待读取" : "暂无额度数据"
        }
    }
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
    private var status=Object(), expiry=Date.distantPast,pin=""
    private var gateway:Object{status["gateway"] as? Object ?? [:]}
    private var running:Bool{gateway["running"] as? Bool == true}
    private var password:Bool{status["passwordEnabled"] as? Bool == true}
    private let all=NSButton(checkboxWithTitle:"允许选择全部聊天",target:nil,action:nil)
    private let requirePassword=NSButton(checkboxWithTitle:"配对后还需密码登录",target:nil,action:nil)
    private let tls=NSButton(checkboxWithTitle:"使用 HTTPS",target:nil,action:nil)
    private var card:NSStackView?
    private var sideWidth:CGFloat{max(187,min(234,round(bounds.width*0.25)))}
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
        for control in [all,tls,requirePassword,hosts] { _ = ButtonHover(control) }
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
        if page == 5 && (Date() >= nextAccountRefresh || loggingIn || waking) { accounts() }
        fetching=true
        owner?.call("status"){[weak self] data in
            guard let self else{return}
            self.fetching=false
            if let error=data["error"] as? String{self.notice.stringValue=error;return}
            let first=self.status.isEmpty
            let changed=self.running != ((data["gateway"] as? Object)?["running"] as? Bool == true)
            let next=data["gateway"] as? Object ?? [:]
            let redraw=next["pairingURL"] as? String != self.gateway["pairingURL"] as? String
                || next["webAddress"] as? String != self.gateway["webAddress"] as? String
                || (self.page == 1 && (self.devices(next) != self.devices(self.gateway) || self.desktopState(next) != self.desktopState(self.gateway)))
                || (next["pinAvailable"] as? Bool != true && !self.pin.isEmpty)
            self.status=data
            if first || reset {self.fields.removeAll();self.configure()}
            if !self.running || self.gateway["pinAvailable"] as? Bool != true {self.pin=""}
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
            self.pin=""
            done?(reply)
            self.refresh(true)
        }
    }
    private func tick(){
        if page == 5 && !showingTasks && window?.isVisible == true {
            for (field,date) in countdowns {
                let text = Self.resetText(date.timeIntervalSinceNow)
                if field.stringValue != text { field.stringValue = text }
            }
        }
        let seconds=Int(ceil(expiry.timeIntervalSinceNow))
        if seconds<=0 && !pin.isEmpty{pin="";render()}
        timerText.stringValue=seconds>0 ? "有效期剩余 \(seconds) 秒" : ""
    }
    private func pair(_ config:Object?=nil){
        var body:Object=["mode":"existing","rotate":true,"apply":config != nil]
        body["config"]=config
        submit("pairing",body){[weak self] result in
            guard let self else{return}
            let formatter=ISO8601DateFormatter()
            formatter.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
            let date=result["expiresAt"] as? String ?? ""
            self.expiry=formatter.date(from:date) ?? ISO8601DateFormatter().date(from:date) ?? .distantPast
            self.pin=result["pin"] as? String ?? ""
            self.page=0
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
    private var accountRequest: String?
    private var pendingAction: (String,Object)?
    private var loginURL: URL?
    private func accounts(_ action:String = "list", _ body:Object = [:]) {
        guard let owner else { return }
        if let accountRequest {
            if action != "list" {
                if accountRequest == "list" && pendingAction == nil { pendingAction = (action,body) }
                else { notice.stringValue = "上次操作尚未完成，请稍后重试" }
            }
            return
        }
        accountRequest = action
        nextAccountRefresh = Date().addingTimeInterval(10)
        var input = body
        input["action"] = action
        if action != "list" { notice.stringValue = "" }
        owner.call("accounts",input) { [weak self] data in
            guard let self else { return }
            self.accountRequest = nil
            defer {
                if let (next,values) = self.pendingAction {
                    self.pendingAction = nil
                    self.accounts(next,values)
                }
            }
            if let error = data["error"] as? String {
                if self.page == 5 { self.notice.stringValue = error }
                self.populateAccountMenu(error)
                if action == "switch" {
                    let alert = NSAlert()
                    alert.messageText = "切换账号失败"
                    alert.informativeText = error
                    alert.runModal()
                }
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
            if Self.completedSwitch(action,body,data) {
                owner.restartDesktopAfterSwitch()
            }
            let changed = !NSDictionary(dictionary:self.accountData).isEqual(to:data)
            if changed {
                let previous = self.accountRows
                if self.loggingIn && data["loggingIn"] as? Bool != true { self.quotaDue.removeAll() }
                self.accountData = data
                if !self.loggingIn { self.loginURL = nil }
                // A scheduled wake can start and finish between two list polls.
                var current = [String:Object]()
                for row in self.accountRows {
                    if let id = row["id"] as? String { current[id] = row }
                }
                for row in previous {
                    guard let id = row["id"] as? String else { continue }
                    guard let new = current[id] else {
                        self.quotas[id] = nil
                        self.quotaDue[id] = nil
                        continue
                    }
                    if row["last"] as? Double != new["last"] as? Double || row["pending"] as? Bool != new["pending"] as? Bool {
                        self.quotaDue[id] = nil
                    }
                }
            }
            self.populateAccountMenu()
            let reading = self.readingQuota
            if self.pendingAction == nil { self.loadQuotas() }
            if self.page == 5 && (changed || reading != self.readingQuota) { self.render() }
        }
    }

    private func confirmAction(_ title:String, _ detail:String, _ action:String, _ input:Object) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle:"确认")
        alert.addButton(withTitle:"取消")
        alert.enableButtonHover()
        alert.beginSheetModal(for:window) { [weak self] result in
            if result == .alertFirstButtonReturn { self?.accounts(action,input) }
        }
    }

    private var showingTasks = false
    private var accountRows: [Object] { accountData["rows"] as? [Object] ?? [] }
    private var queued: [String] { accountData["queued"] as? [String] ?? [] }
    private var waking: Bool { accountData["running"] is String || !queued.isEmpty }
    private var loggingIn: Bool { accountData["loggingIn"] as? Bool == true }

    private weak var openAccountMenu: NSMenu?
    private var menuTimer: Timer?
    private var menuQuotas = [String:MenuQuotaGroup]()
    // The menu and saved accounts tab share one batch of concurrent quota reads.
    // Keep results out of the saved index and the shared gateway status.
    private var quotas = [String:QuotaSnapshot]()
    private var quotaDue = [String:Date]()
    private var readingQuota = false
    private var countdowns = [(NSTextField,Date)]()

    private func loadQuotas() {
        let visibleTab = page == 5 && !showingTasks && window?.isVisible == true
        guard visibleTab || openAccountMenu != nil, !loggingIn, !waking,
              accountRequest == nil, !readingQuota, let owner else { return }
        func due(_ id:String) -> Date { quotaDue[id] ?? .distantPast }
        let ids = accountRows.filter { $0["needsLogin"] as? Bool != true }.compactMap { $0["id"] as? String }
        let now = Date()
        let batch = Array(ids.filter { due($0) <= now }.sorted { due($0) < due($1) }.prefix(6))
        guard !batch.isEmpty else { return }
        readingQuota = true
        owner.call("accounts",["action":"quota","ids":batch]) { [weak self] reply in
            guard let self else { return }
            self.readingQuota = false
            for id in batch where self.accountRows.contains(where: { $0["id"] as? String == id }) {
                let data = reply[id] as? Object ?? ["error":reply["error"] ?? "额度查询失败"]
                let snapshot = QuotaSnapshot(data,cached:self.quotas[id])
                self.quotas[id] = snapshot
                let now = Date()
                var due = now.addingTimeInterval(snapshot.error == nil ? 300 : 60)
                if snapshot.error == nil {
                    for reset in snapshot.windows.compactMap({ $0.reset }) where reset > now {
                        due = min(due,reset)
                    }
                }
                self.quotaDue[id] = due
                self.menuQuotas[id]?.update(snapshot)
            }
            self.loadQuotas()
            if self.page == 5 && !self.showingTasks {
                self.render()
            }
        }
    }

    @objc private func changeAccountTab(_ tabs:NSSegmentedControl) {
        showingTasks = tabs.selectedSegment == 1
        document.scroll(.zero)
        loadQuotas()
        render()
    }

    private func quotaLines(_ snapshot: QuotaSnapshot) -> [NSView] {
        if snapshot.windows.isEmpty {
            let message = hint(snapshot.message)
            message.toolTip = snapshot.error
            return [message]
        }
        return snapshot.windows.map { quotaLine($0,error:snapshot.error) }
    }

    private func quotaLine(_ quota: QuotaSnapshot.Window, error: String?) -> NSView {
        let title = quota.title + "额度"
        let remaining = quota.remaining
        let name = label(title,13,.medium)
        name.widthAnchor.constraint(equalToConstant:74).isActive = true
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = false
        bar.controlSize = .small
        bar.minValue = 0
        bar.maxValue = 100
        bar.doubleValue = remaining
        bar.setAccessibilityLabel(title + "剩余")
        bar.setContentHuggingPriority(.defaultLow,for:.horizontal)
        bar.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let percent = label("剩余 \(Int(remaining.rounded()))%",12,.medium)
        percent.font = .monospacedDigitSystemFont(ofSize:12,weight:.medium)
        percent.alignment = .right
        percent.widthAnchor.constraint(equalToConstant:72).isActive = true
        if remaining <= 20 { percent.textColor = remaining <= 5 ? .systemRed : .systemOrange }
        let reset = label("",12,.regular,.secondaryLabelColor)
        reset.alignment = .right
        reset.widthAnchor.constraint(equalToConstant:134).isActive = true
        if let error {
            reset.stringValue = "刷新失败，显示缓存"
            reset.toolTip = error
        } else if let date = quota.reset {
            reset.stringValue = Self.resetText(date.timeIntervalSinceNow)
            reset.toolTip = DateFormatter.localizedString(from:date,dateStyle:.medium,timeStyle:.short)
            countdowns.append((reset,date))
        } else {
            reset.stringValue = "重置时间未知"
        }
        return row(name,bar,percent,reset)
    }

    static func resetText(_ seconds:TimeInterval, compact:Bool = false) -> String {
        if seconds <= 0 { return "已到重置时间" }
        if seconds < 60 { return compact ? "\(Int(ceil(seconds)))秒后重置" : "不到 1 分钟后重置" }
        let minutes = Int(ceil(seconds/60))
        let hours = minutes / 60
        if compact {
            if hours >= 24 { return "\(hours/24)天\(hours%24)时后重置" }
            if hours == 0 { return "\(minutes)分钟后重置" }
            return "\(hours)时\(minutes%60)分后重置"
        }
        if hours >= 24 {
            return "\(hours/24) 天" + (hours%24 == 0 ? "" : " \(hours%24) 小时") + "后重置"
        }
        if hours == 0 { return "\(minutes) 分钟后重置" }
        return "\(hours) 小时" + (minutes%60 == 0 ? "" : " \(minutes%60) 分") + "后重置"
    }

    private func showTaskEditor(_ task:Object? = nil, immediate:Bool = false) {
        guard let window else { return }
        let picker = WakePicker(accountRows,immediate:immediate,task:task)
        let alert = NSAlert()
        alert.messageText = immediate ? "立即唤醒" : task == nil ? "添加唤醒任务" : "编辑唤醒任务"
        alert.informativeText = immediate
            ? "每个选中账号将依次发送一次模型请求，可能消耗额度。不会切换默认账号或更改定时任务。"
            : "同一账号可加入多个任务。每个任务按 Mac 本地时间独立执行，每个选中账号都会发送一次模型请求，可能消耗额度。"
        alert.accessoryView = picker
        let submit = alert.addButton(withTitle:"")
        picker.selectionChanged = { [weak submit] count in
            submit?.isEnabled = count > 0
            submit?.title = (immediate ? "确认唤醒" : "保存任务") + "（\(count)）"
        }
        picker.selectionChanged?(picker.ids.count)
        alert.addButton(withTitle:"取消")
        alert.enableButtonHover()
        alert.beginSheetModal(for:window) { [weak self] result in
            guard result == .alertFirstButtonReturn, !picker.ids.isEmpty else { return }
            var input:Object = ["ids":picker.ids]
            if let editor = picker.editor {
                input["schedule"] = editor.value()
                input["name"] = picker.name.stringValue
                input["taskId"] = task?["id"]
            }
            self?.accounts(immediate ? "wake" : task == nil ? "schedule" : "editTask",input)
        }
    }

    private var wakeTasks: [Object] { accountData["tasks"] as? [Object] ?? [] }

    private func taskViews() -> [NSView] {
        let add = ActionButton("添加唤醒任务…",primary:true) { [weak self] in self?.showTaskEditor() }
        let wake = ActionButton("立即唤醒…") { [weak self] in self?.showTaskEditor(immediate:true) }
        add.isEnabled = !loggingIn && !accountRows.isEmpty
        wake.isEnabled = add.isEnabled && !waking
        var content:[NSView] = [row(add,wake,NSView())]
        if accountRows.isEmpty { return content + [hint("请先在「已保存账号」中添加账号。")] }
        if loggingIn { content.append(hint("请先完成或取消登录。")) }
        func date(_ time:Any?) -> String {
            guard let seconds = time as? Double else { return "" }
            return DateFormatter.localizedString(from:Date(timeIntervalSince1970:seconds),dateStyle:.short,timeStyle:.short)
        }
        var names = [String:String]()
        for account in accountRows {
            if let id = account["id"] as? String { names[id] = account["label"] as? String }
        }
        let running = accountData["running"] as? String
        let runningTask = accountData["runningTask"] as? String
        if wakeTasks.isEmpty { content.append(box([hint("暂无定时任务。添加时可一次选择多个账号。")])) }
        for task in wakeTasks {
            guard let id = task["id"] as? String, let name = task["name"] as? String,
                  let ids = task["ids"] as? [String], let plan = task["schedule"] as? Object else { continue }
            let paused = !(task["next"] is NSNumber)
            let remaining = task["remaining"] as? [String] ?? []
            let results = task["results"] as? [String:String] ?? [:]
            let busy = runningTask == id || !remaining.isEmpty
            let title = label(name,15,.semibold)
            title.toolTip = name
            let edit = ActionButton("编辑…") { [weak self] in self?.showTaskEditor(task) }
            let toggle = ActionButton(paused ? "恢复" : "暂停") { [weak self] in
                self?.accounts(paused ? "resumeTask" : "pauseTask",["taskId":id])
            }
            let remove = ActionButton("删除") { [weak self] in
                self?.confirmAction("删除「\(name)」？","仅删除此任务，保留所有账号和其他任务。","deleteTask",["taskId":id])
            }
            for button in [edit,toggle,remove] { button.isEnabled = !loggingIn && !busy }
            let status = busy ? "执行中" : paused ? "已暂停" : "下次 \(date(task["next"]))"
            let timing = label("\(WakeEditor.summary(plan))   ·   \(status)",13,.medium,
                               busy ? .controlAccentColor : .secondaryLabelColor)
            var details:[NSView] = [row(title,NSView(),edit,toggle,remove),timing]
            let last = date(task["last"])
            details.append(label("\(ids.count) 个账号" + (last.isEmpty ? "" : "   ·   最近执行 \(last)"),12,.medium,.secondaryLabelColor))
            for member in ids {
                let account = label(names[member] ?? "未知账号",13)
                account.lineBreakMode = .byTruncatingMiddle
                account.toolTip = names[member]
                let active = runningTask == id && running == member
                let result = active ? "正在唤醒…" : remaining.contains(member) ? "等待唤醒" : results[member]
                let line = row(account,NSView())
                if let result {
                    let color:NSColor = active ? .controlAccentColor : result == "唤醒成功" ? .systemGreen : .secondaryLabelColor
                    let message = label(result,12,.medium,color)
                    message.toolTip = result
                    message.widthAnchor.constraint(lessThanOrEqualToConstant:180).isActive = true
                    message.setContentCompressionResistancePriority(.defaultHigh,for:.horizontal)
                    line.addArrangedSubview(message)
                }
                details.append(line)
            }
            let card = box(details,16)
            card.spacing = 9
            card.layer?.borderWidth = 1
            card.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.16).cgColor
            content.append(card)
        }

        // Ad hoc calls have no schedule and never count as saved tasks.
        var manual = [NSView]()
        for account in accountRows {
            guard let id = account["id"] as? String, let name = names[id] else { continue }
            let active = runningTask == nil && running == id
            let waiting = queued.contains(id)
            let result = active ? "正在唤醒…" : waiting ? "等待唤醒" : account["result"] as? String
            if let result {
                let when = waiting || active ? "" : date(account["manualAt"])
                manual.append(hint("\(name)\n\(when.isEmpty ? "" : when + "   ·   ")\(result)"))
            }
        }
        if !manual.isEmpty { content += [label("手动唤醒记录",15,.semibold),box(manual)] }
        content.append(hint("唤醒使用独立的临时会话，可能消耗额度。关闭设置窗口后仍按计划执行，退出应用后暂停。"))
        return content
    }

    private func accountViews() -> [NSView] {
        let count = wakeTasks.count
        let tabs = NSSegmentedControl(labels:["已保存账号 · \(accountRows.count)","唤醒任务 · \(count)"],
                                     trackingMode:.selectOne,target:self,action:#selector(changeAccountTab(_:)))
        tabs.segmentDistribution = .fillEqually
        tabs.selectedSegment = showingTasks ? 1 : 0
        tabs.controlSize = .large
        _ = ButtonHover(tabs)
        var content:[NSView] = [tabs]
        if let message = accountData["message"] as? String, !message.isEmpty { content.append(hint(message)) }
        if showingTasks { return content + taskViews() }

        let login = loggingIn
        let warning = accountData["warning"] as? String
        let add = ActionButton(login ? "取消登录" : "添加账号…",primary:!login) { [weak self] in
            self?.accounts(login ? "cancel" : "login")
        }
        add.isEnabled = !waking
        let refresh = ActionButton(readingQuota ? "正在读取额度…" : "刷新额度") { [weak self] in
            self?.quotaDue.removeAll()
            self?.loadQuotas()
            self?.render()
        }
        refresh.isEnabled = !readingQuota && !login && !waking && !accountRows.isEmpty
        content.append(row(add,refresh,NSView()))
        if !accountRows.isEmpty {
            content.append(hint("「立即唤醒」会用该账号发送一次模型请求，可能消耗额度。"))
        }
        if let warning { content.append(hint(warning)) }
        if login {
            content.append(hint("请在浏览器选择账号。也可以复制链接至无痕窗口登录，请勿分享链接。"))
            if let url = loginURL {
                content.append(row(ActionButton("复制登录链接") {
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
        if accountRows.isEmpty && warning == nil && !login { content.append(hint("未检测到本机 ChatGPT 登录，可添加账号。")) }
        let green = NSColor(name:nil) { appearance in
            appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua ? .systemGreen :
                NSColor(srgbRed:0.03,green:0.43,blue:0.22,alpha:1)
        }
        for account in accountRows {
            guard let id = account["id"] as? String, let name = account["label"] as? String else { continue }
            let active = account["active"] as? Bool == true
            let needsLogin = account["needsLogin"] as? Bool == true
            let replace = active && account["pending"] as? Bool == true
            let title = label(name,14,.semibold,active ? green : .labelColor)
            title.toolTip = name
            title.lineBreakMode = .byTruncatingMiddle
            let header = row(title,NSView())
            header.heightAnchor.constraint(greaterThanOrEqualToConstant:28).isActive = true
            if active {
                let badge = label("● 已登录",12,.semibold,green)
                badge.setContentCompressionResistancePriority(.required,for:.horizontal)
                header.addArrangedSubview(badge)
            }
            if needsLogin {
                let loginAgain = ActionButton("重新登录…") { [weak self] in self?.accounts("login") }
                loginAgain.isEnabled = !login && !waking
                header.addArrangedSubview(loginAgain)
            } else {
                let running = accountData["running"] as? String == id
                let wake = ActionButton(running ? "正在唤醒…" : queued.contains(id) ? "等待唤醒" : "立即唤醒") { [weak self] in
                    self?.accounts("wake",["id":id])
                }
                wake.isEnabled = !login && !waking
                wake.setAccessibilityLabel("\(wake.title) \(name)")
                header.addArrangedSubview(wake)
                if !active || replace {
                    let use = ActionButton(replace ? "应用新登录" : "切换") { [weak self] in
                        if replace {
                            self?.confirmSwitch(id,name)
                        } else {
                            self?.accounts("switch",["id":id])
                        }
                    }
                    use.isEnabled = !login && !waking && warning == nil
                    header.addArrangedSubview(use)
                }
            }
            if !active {
                let remove = ActionButton("移除") { [weak self] in
                    self?.confirmAction("移除 \(name)？","会删除本机登录副本，并从各任务中移除该账号。没有其他账号的任务会一并删除。","remove",["id":id])
                }
                remove.isEnabled = !waking && !login
                header.addArrangedSubview(remove)
            }
            let details = box(needsLogin
                ? [header,hint("未找到本地凭据。请重新登录同一账号，原唤醒任务会保留。")]
                : [header] + quotaLines(quotas[id] ?? QuotaSnapshot()),16)
            details.spacing = 10
            if active { details.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.09).cgColor }
            content.append(details)
        }
        content.append(hint("登录凭据保存在本机私有目录中，未加密。请勿分享账号文件。"))
        return content
    }

    private func render(){
        countdowns.removeAll()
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
                let link = gateway["pairingURL"] as? String ?? address
                var intro:[NSView]=[heading("连接手机"),hint("用手机相机或 iOS 客户端扫码，\n再输入八位配对码。")]
                if let value=gateway["fingerprint"] as? String {
                    let fingerprint = label("指纹  \(value.prefix(8))…\(value.suffix(8))",12,.medium)
                    fingerprint.toolTip = value
                    intro.append(fingerprint)
                }
                if !pin.isEmpty{
                    let code=label(pin,25,.bold,.systemBlue)
                    code.font = .monospacedDigitSystemFont(ofSize:25,weight:.bold)
                    code.isSelectable=true
                    intro += [code,timerText]
                }
                intro.append(row(ActionButton("生成配对码",primary:true){[weak self] in self?.pair()},NSView()))
                let pad=box([qr(link,164)],10)
                pad.layer?.backgroundColor=NSColor.white.cgColor
                let info=box(intro,0)
                let pair=box([row(info,pad)],21)
                info.widthAnchor.constraint(equalTo:pair.widthAnchor,constant: -236).isActive=true
                pair.layer?.backgroundColor=NSColor.systemBlue.withAlphaComponent(0.13).cgColor
                let url=label(address,13,.medium)
                url.isSelectable=true
                content=[pair,heading("连接信息"),box([
                    row(label("网页地址"),NSView(),url,ActionButton("复制"){NSPasteboard.general.clearContents();NSPasteboard.general.setString(address,forType:.string)}),
                    row(label("配对链接"),NSView(),ActionButton("复制链接"){NSPasteboard.general.clearContents();NSPasteboard.general.setString(link,forType:.string)}),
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
                let lastSeen = label(when,12,.regular,.secondaryLabelColor)
                lastSeen.setContentCompressionResistancePriority(.defaultHigh,for:.horizontal)
                let device = box([label(d["name"] as? String ?? "设备"),lastSeen],0)
                device.spacing = 4
                let status = label(online ? "在线":"离线",12,.medium,online ? .systemGreen:.secondaryLabelColor)
                status.setContentCompressionResistancePriority(.required,for:.horizontal)
                let revoke = ActionButton("撤销") { [weak self] in self?.submit("revoke",["id":key]) }
                rows.append(row(contentSymbol("iphone.gen3", size: 20),device,NSView(),status,revoke))
            }
            if rows.isEmpty{rows.append(hint(running ? "暂无已配对设备":"开启服务后可管理已配对设备"))}
            content=[heading("已配对设备 · \(devices.count)"),box(rows),hint("撤销授权后，该设备必须重新配对才能访问这台 Mac。"),heading("桌面会话"),box([label(desktopState(gateway))])]
        case 2:
            var rows:[NSView]=[row(label("网卡"),hosts,ActionButton("刷新"){[weak self] in self?.updateHosts(nil)}),field("webPort","网页端口",String(c["webPort"] as? Int ?? 47832)),row(ActionButton(advanced ? "▾ 高级设置":"▸ 高级设置"){[weak self] in self?.advanced.toggle();self?.render()},NSView())]
            if advanced{
                rows += [field("port","网关端口",String(c["port"] as? Int ?? 9443)),field("name","电脑名称",c["name"] as? String ?? "Mac"),field("binary","Codex 路径",c["codexBinary"] as? String ?? "","自动检测"),all]
                if all.state == .off {rows.append(field("ids","授权聊天 ID",(c["threads"] as? [Object] ?? []).compactMap{$0["id"] as? String}.joined(separator:" "),"用空格分隔"))}
            }
            rows.append(hint("启动时会尝试恢复上次使用的地址。HTTP 会明文传输数据，请仅在可信的私人网络中使用。"))
            rows.append(row(ActionButton(running ? "应用设置并生成新码":"启用局域网访问",primary:true){[weak self] in self?.apply()},NSView()))
            content=[row(contentSymbol("wifi", size: 17),heading("网络接口"),NSView()),hint("选择手机所在网络的 Wi-Fi 或以太网地址。"),box(rows)]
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
            content=[row(contentSymbol("lock", size: 18),heading("二次验证"),NSView()),hint("开启后，已配对的设备也需要密码才能访问聊天。"),box(rows)]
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
            content=[row(contentSymbol("checkmark.shield", size: 18),heading("网页协议"),NSView()),hint("更换协议或域名后，请用新地址重新配对。"),box(rows)]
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
        for control in [mode,weekday,hours] { _ = ButtonHover(control) }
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

final class WakePicker: NSView {
    let editor: WakeEditor?
    let name = NSTextField()
    private var choices = [(String,NSButton)]()
    var ids: [String] { choices.compactMap { $0.1.state == .on ? $0.0 : nil } }
    var selectionChanged: ((Int)->Void)?
    private let all = NSButton(checkboxWithTitle:"全选",target:nil,action:nil)

    init(_ accounts:[Object], immediate:Bool, task:Object? = nil) {
        let selected = Set(task?["ids"] as? [String] ?? [])
        editor = immediate ? nil : WakeEditor(task?["schedule"] as? Object ?? ["kind":"daily","time":"08:00"])
        let rows = CGFloat(accounts.count) * 30
        let height = min(120,rows)
        super.init(frame:NSRect(x:0,y:0,width:340,height:height + (immediate ? 32 : 158)))
        let offset:CGFloat = immediate ? 0 : 88
        if let editor {
            name.frame = NSRect(x:0,y:height+126,width:340,height:26)
            name.placeholderString = "任务名称（留空自动命名）"
            name.stringValue = task?["name"] as? String ?? ""
            name.setAccessibilityLabel("任务名称")
            addSubview(name)
            editor.mode.item(at:0)?.isHidden = true
            addSubview(editor)
        }
        all.frame = NSRect(x:0,y:offset+height+5,width:160,height:24)
        all.target = self
        all.action = #selector(selectAllAccounts)
        addSubview(all)
        _ = ButtonHover(all)
        let scroll = NSScrollView(frame:NSRect(x:0,y:offset,width:340,height:height))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let list = TopDocument(frame:NSRect(x:0,y:0,width:320,height:rows))
        scroll.documentView = list
        addSubview(scroll)
        for (i,account) in accounts.enumerated() {
            guard let id = account["id"] as? String, let name = account["label"] as? String else { continue }
            let button = NSButton(checkboxWithTitle:name,target:self,action:#selector(updateSelection))
            button.frame = NSRect(x:0,y:CGFloat(i)*30,width:320,height:28)
            button.lineBreakMode = .byTruncatingMiddle
            button.state = selected.contains(id) ? .on : .off
            button.toolTip = name
            _ = ButtonHover(button)
            list.addSubview(button)
            choices.append((id,button))
        }
        updateSelection()
    }
    required init?(coder:NSCoder) { fatalError() }
    @objc private func selectAllAccounts() {
        for (_,button) in choices { button.state = all.state }
        updateSelection()
    }
    @objc private func updateSelection() {
        let count = ids.count
        all.state = count == choices.count ? .on : .off
        selectionChanged?(count)
    }
}

final class MenuQuotaBar: NSProgressIndicator {
    static func color(for remaining:Double) -> NSColor {
        if remaining < 5 { return .systemRed }
        if remaining < 20 { return .systemOrange }
        return .systemGreen
    }

    override func draw(_ dirtyRect:NSRect) {
        let track = bounds.insetBy(dx:0,dy:3)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect:track,xRadius:3,yRadius:3).fill()
        guard doubleValue > 0 else { return }
        var fill = track
        fill.size.width *= min(doubleValue / maxValue, 1)
        Self.color(for:doubleValue).setFill()
        let radius = min(fill.width / 2, 3)
        NSBezierPath(roundedRect:fill,xRadius:radius,yRadius:radius).fill()
    }
}

private final class MenuQuotaGroup: NSView {
    private(set) var meters = [MenuQuotaView]()

    func update(_ snapshot: QuotaSnapshot) {
        // Keep the menu item and its action fixed as asynchronous replies arrive.
        if snapshot.windows.isEmpty {
            meters.removeAll()
            let message = label(snapshot.message,12,.regular,.secondaryLabelColor)
            message.frame = NSRect(x:0,y:17,width:bounds.width,height:18)
            message.toolTip = snapshot.error
            subviews = [message]
            return
        }
        if meters.map({ $0.title }) != snapshot.windows.map({ $0.title }) {
            let gap: CGFloat = 14
            let width = (bounds.width + gap) / CGFloat(snapshot.windows.count) - gap
            meters = snapshot.windows.enumerated().map { index,quota in
                MenuQuotaView(quota.title,x:CGFloat(index)*(width+gap),width:width)
            }
            subviews = meters
        }
        for (meter,quota) in zip(meters,snapshot.windows) {
            meter.update(quota,error:snapshot.error)
        }
    }
}

private final class MenuQuotaView: NSView {
    let title: String
    private let percent = label("",11,.medium)
    private let bar = MenuQuotaBar()
    private let reset = label("",10,.regular,.secondaryLabelColor)
    private var resetAt: Date?

    init(_ title:String, x:CGFloat, width:CGFloat) {
        self.title = title
        super.init(frame:NSRect(x:x,y:0,width:width,height:51))
        let caption = label(width > 100 ? title + "额度" : title,11,.medium,.secondaryLabelColor)
        caption.frame = NSRect(x:0,y:34,width:width-42,height:16)
        percent.frame = NSRect(x:width-42,y:34,width:42,height:16)
        percent.font = .monospacedDigitSystemFont(ofSize:11,weight:.medium)
        percent.alignment = .right
        bar.style = .bar
        bar.isIndeterminate = false
        bar.controlSize = .small
        bar.maxValue = 100
        bar.frame = NSRect(x:0,y:20,width:width,height:12)
        bar.setAccessibilityLabel(title + "剩余额度")
        reset.frame = NSRect(x:0,y:0,width:width,height:15)
        reset.font = .monospacedDigitSystemFont(ofSize:10,weight:.regular)
        [caption,percent,bar,reset].forEach { addSubview($0) }
    }
    required init?(coder:NSCoder) { fatalError() }

    func update(_ quota: QuotaSnapshot.Window, error: String?) {
        resetAt = error == nil ? quota.reset : nil
        if let error {
            reset.stringValue = "刷新失败 · 缓存"
            reset.toolTip = error
        } else if let resetAt {
            reset.toolTip = DateFormatter.localizedString(from:resetAt,dateStyle:.medium,timeStyle:.short)
            updateCountdown()
        } else {
            reset.stringValue = "重置时间未知"
            reset.toolTip = nil
        }
        let value = quota.remaining
        bar.doubleValue = value
        bar.needsDisplay = true
        percent.stringValue = "\(Int(value.rounded()))%"
        percent.textColor = value < 20 ? MenuQuotaBar.color(for:value) : .labelColor
        toolTip = error ?? "剩余 " + percent.stringValue
    }

    func updateCountdown(now:Date = Date()) {
        guard let resetAt else { return }
        let text = Settings.resetText(resetAt.timeIntervalSince(now), compact:true)
        if reset.stringValue != text { reset.stringValue = text }
    }
}

extension Settings: NSMenuDelegate {
    func menuWillOpen(_ menu:NSMenu) {
        openAccountMenu = menu
        menuTimer?.invalidate()
        let timer = Timer(fire:Date().addingTimeInterval(1),interval:1,repeats:true) { [weak self] _ in
            guard let self else { return }
            let now = Date()
            for group in self.menuQuotas.values {
                group.meters.forEach { $0.updateCountdown(now:now) }
            }
            self.loadQuotas()
        }
        menuTimer = timer
        RunLoop.main.add(timer,forMode:.common)
        // Show cached values immediately, but refresh even within the five-minute interval.
        quotaDue.removeAll()
        populateAccountMenu(refreshing:true)
        accounts()
    }

    func menuDidClose(_ menu:NSMenu) {
        menuTimer?.invalidate()
        menuTimer = nil
        openAccountMenu = nil
        menuQuotas.removeAll()
    }

    static func completedSwitch(_ action:String, _ request:Object, _ reply:Object) -> Bool {
        guard action == "switch", reply["error"] == nil, let id = request["id"] as? String,
              let rows = reply["rows"] as? [Object] else { return false }
        return rows.contains { row in
            row["id"] as? String == id && row["active"] as? Bool == true && row["pending"] as? Bool != true
        }
    }

    private func confirmSwitch(_ id:String, _ name:String, fromMenu:Bool = false) {
        let title = "切换到 \(name)？"
        let detail = "切换成功后会自动退出并重新打开正在运行的 Codex 桌面应用（含集成 Codex 的 ChatGPT）。请先保存工作并等待任务完成。"
        if !fromMenu {
            confirmAction(title,detail,"switch",["id":id])
            return
        }
        NSApp.activate(ignoringOtherApps:true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle:"切换")
        alert.addButton(withTitle:"取消")
        alert.enableButtonHover()
        if alert.runModal() == .alertFirstButtonReturn { accounts("switch",["id":id]) }
    }

    private func populateAccountMenu(_ error:String? = nil, refreshing:Bool = false) {
        guard let menu = openAccountMenu else { return }
        while let first = menu.items.first, !first.isSeparatorItem { menu.removeItem(at:0) }
        menuQuotas.removeAll()
        let warning = error ?? accountData["warning"] as? String
        if accountRows.isEmpty || warning != nil {
            let message = warning ?? (accountData["rows"] == nil ? "正在读取账号…" : "暂无已保存账号")
            menu.insertItem(withTitle:message,action:nil,keyEquivalent:"",at:0)
        }
        for account in accountRows.reversed() {
            guard let id = account["id"] as? String, let name = account["label"] as? String else { continue }
            let active = account["active"] as? Bool == true
            let needsLogin = account["needsLogin"] as? Bool == true
            let pending = active && account["pending"] as? Bool == true
            // Hide the workspace suffix only in the menu.
            let parts = name.components(separatedBy:" · ")
            let display = parts.count >= 3 ? parts.dropLast().joined(separator:" · ") : name
            let entry = NSMenuItem(title:display,action:nil,keyEquivalent:"")
            let view = NSView(frame:NSRect(x:0,y:0,width:268,height:92))
            let title = label(pending ? "当前 · " + display : display,13,.semibold)
            title.lineBreakMode = .byTruncatingMiddle
            title.toolTip = display
            title.frame = NSRect(x:14,y:64,width:240,height:19)
            view.addSubview(title)
            if needsLogin {
                let hint = label("请重新登录此账号",12,.regular,.secondaryLabelColor)
                hint.frame = NSRect(x:14,y:25,width:158,height:18)
                view.addSubview(hint)
            } else {
                let group = MenuQuotaGroup(frame:NSRect(x:14,y:8,width:174,height:51))
                view.addSubview(group)
                menuQuotas[id] = group
                group.update(quotas[id] ?? QuotaSnapshot())
            }
            if active && !pending && !needsLogin {
                let badge = label("● 当前",12,.semibold,.systemGreen)
                badge.alignment = .center
                badge.frame = NSRect(x:198,y:25,width:60,height:18)
                view.addSubview(badge)
            } else {
                let button = ActionButton(needsLogin ? "重新登录…" : pending ? "应用" : "切换") { [weak self, weak menu] in
                    menu?.cancelTracking()
                    DispatchQueue.main.async {
                        if needsLogin {
                            guard let self else { return }
                            self.window?.makeKeyAndOrderFront(nil)
                            NSApp.activate(ignoringOtherApps:true)
                            self.showingTasks = false
                            self.go(5)
                            self.accounts("login")
                        } else if pending {
                            self?.confirmSwitch(id,name,fromMenu:true)
                        } else {
                            self?.accounts("switch",["id":id])
                        }
                    }
                }
                button.controlSize = .small
                button.frame = NSRect(x:needsLogin ? 172 : 198,y:21,width:needsLogin ? 86 : 60,height:26)
                if pending && !needsLogin { button.toolTip = "应用新登录" }
                button.isEnabled = !refreshing && (needsLogin || warning == nil) && !loggingIn && !waking && pendingAction == nil
                view.addSubview(button)
            }
            entry.view = view
            menu.insertItem(entry,at:0)
        }
    }
}
