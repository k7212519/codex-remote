import AppKit
import ServiceManagement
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
    func rename(_ title: String) {
        caption.stringValue = title
        setAccessibilityLabel(title)
        needsLayout = true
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
        let key: String
        var title: String { key == "weekly" ? tr("周","Week") : tr("5 小时","5 hr") }
        let remaining: Double
        let reset: Date?
    }
    let windows: [Window]
    let error: String?
    let loading: Bool
    var message: String {
        if error != nil { return tr("读取失败","Read failed") }
        return loading ? tr("等待读取","Loading…") : tr("暂无额度数据","No quota data")
    }

    init(_ data: Object? = nil, cached: QuotaSnapshot? = nil) {
        loading = data == nil
        error = data?["error"] as? String
        if error != nil {
            windows = cached?.windows ?? []
        } else {
            windows = ["fiveHour","weekly"].compactMap { key in
                guard let entry = data?[key] as? Object,
                      let remaining = entry["remainingPercent"] as? Double else { return nil }
                let reset = (entry["resetsAt"] as? Double).map { Date(timeIntervalSince1970:$0) }
                return Window(key:key,remaining:remaining,reset:reset)
            }
        }
    }
}

final class Settings:NSView {
    weak var owner:Menu?
    override var isFlipped:Bool{true}
    private let document=TopDocument(),scroll=NSScrollView(), side=NSVisualEffectView()
    private let title=label(tr("远程连接","Connection"),22,.semibold),state=label("",12,.medium)
    private let notice=label("",12,.medium,.systemRed)
    private let footer=label("",12,.medium,.secondaryLabelColor)
    private let timerText=label("",12,.regular,.secondaryLabelColor)
    private var names: [String] { [tr("远程连接","Connection"),tr("配对设备","Devices"),tr("局域网","Network"),tr("访问密码","Password"),tr("网页 HTTPS","Web HTTPS"),tr("账号与唤醒","Accounts"),tr("设置","Settings")] }
    private let connectionGroup = label(tr("连接","Overview"),12,.medium,.secondaryLabelColor)
    private let networkGroup = label(tr("网络与安全","Network & Security"),12,.medium,.secondaryLabelColor)
    lazy var loginItem: LoginItem = SMAppService.mainApp
    private var loginStatus: SMAppService.Status?
    private var loginFailure: String?
    private var autoTitle: String { tr("额度恢复后自动继续任务","Auto-continue after quota resets") }
    private var autoEnabled: Bool?
    private var autoMessage = ""
    private var autoPending = 0
    private var autoSaving = false
    private var autoRequest: UUID?
    private weak var menuAutoSwitch: NSSwitch?
    private weak var menuAutoDetail: NSTextField?
    private var buttons=[SidebarButton]()
    private var fields=[String:NSTextField]()
    private let hosts=NSPopUpButton()
    private var hostValues=[String]()
    private var page=0, busy=false, advanced=false
    private var statusRequest: UUID?
    private var addingDevice = false
    private enum PairingCode: Equatable {
        case idle, generating, active(String, Date), expired, failed

        var isValid: Bool {
            guard case let .active(_, expiry) = self else { return false }
            return expiry > Date()
        }
    }
    private var pairingCode = PairingCode.idle
    private var status=Object()
    private var gateway:Object{status["gateway"] as? Object ?? [:]}
    private var running:Bool{gateway["running"] as? Bool == true}
    private var password:Bool{status["passwordEnabled"] as? Bool == true}
    private let all=NSButton(checkboxWithTitle:tr("允许选择全部聊天","Allow all chats"),target:nil,action:nil)
    private let requirePassword=NSButton(checkboxWithTitle:tr("配对后还需密码登录","Require a password after pairing"),target:nil,action:nil)
    private let tls=NSButton(checkboxWithTitle:tr("使用 HTTPS","Use HTTPS"),target:nil,action:nil)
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
        place(connectionGroup,23,103,154,19)
        place(networkGroup,23,257,154,19)
        let icons: [(String, CGFloat)] = [
            ("antenna.radiowaves.left.and.right", 17), ("macbook.and.iphone", 15),
            ("wifi", 16), ("key", 16), ("checkmark.shield", 17), ("person.2", 15), ("gearshape", 17)
        ]
        for i in names.indices {
            let button = SidebarButton(names[i], symbol: icons[i].0, size: icons[i].1) { [weak self] in self?.go(i) }
            place(button, 12, 0, sideWidth-24, 40)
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
        // Compact the navigation only when the window approaches its minimum height.
        let step = min(42, floor((bounds.height - 232) / 7))
        networkGroup.frame.origin.y = bounds.height - (124 + step * 3 + 7) - 19
        for (index, page) in AppPreferences.sidebarOrder.enumerated() {
            let top = 124 + CGFloat(index) * step + (index >= 3 ? 30 : 0) + (page == AppPreferences.settingsPage ? 6 : 0)
            buttons[page].frame = NSRect(x:12,y:bounds.height-top-step+2,width:w-24,height:step-2)
        }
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
        addingDevice = false
        if page != n {fields.removeAll();advanced=false;document.scroll(.zero)}
        page=n;notice.stringValue=""
        if n == 5 { accounts() }
        if n == AppPreferences.settingsPage { autoContinue() }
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
        guard gateway["running"] as? Bool == true else { return tr("服务已停止","Service stopped") }
        let chats = gateway["chats"] as? [Object] ?? []
        if chats.contains(where: { $0["appServer"] as? Bool == true }) { return tr("已直连 Codex 运行时","Connected to the Codex runtime") }
        if chats.contains(where: { $0["macRun"] as? Bool == true }) { return tr("Mac 正在实时执行手机任务","Mac is running a task from your phone") }
        if chats.contains(where: { $0["ready"] as? Bool == true }) { return tr("桌面会话已就绪","Desktop session ready") }
        if chats.contains(where: { $0["windowLinked"] as? Bool == true }) { return tr("正在同步桌面窗口","Syncing the desktop window") }
        return tr("尚未连接实时桌面会话","No live desktop session connected")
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
        guard statusRequest == nil, !busy else { return }
        if page == AppPreferences.settingsPage { autoContinue() }
        if page == 5 && (Date() >= nextAccountRefresh || loggingIn || waking) { accounts() }
        let request = UUID()
        statusRequest = request
        owner?.call("status"){[weak self] data in
            guard let self, self.statusRequest == request else { return }
            self.statusRequest = nil
            if let error=data["error"] as? String{self.notice.stringValue=serviceMessage(error);return}
            let first=self.status.isEmpty
            let changed=self.running != ((data["gateway"] as? Object)?["running"] as? Bool == true)
            let next=data["gateway"] as? Object ?? [:]
            let count = (next["devices"] as? [Object])?.count ?? 0
            let previousCount = (self.gateway["devices"] as? [Object])?.count ?? 0
            if count == 0 || count > previousCount || changed { self.addingDevice = false }
            let previousCode = self.pairingCode
            if next["pinAvailable"] as? Bool != true {
                if changed || count > previousCount {
                    self.pairingCode = .idle
                } else if case .active = previousCode {
                    self.pairingCode = previousCode.isValid ? .idle : .expired
                }
            }
            let redraw=next["pairingURL"] as? String != self.gateway["pairingURL"] as? String
                || next["webAddress"] as? String != self.gateway["webAddress"] as? String
                || (self.page == 0 && count != previousCount)
                || (self.page == 1 && (self.devices(next) != self.devices(self.gateway) || self.desktopState(next) != self.desktopState(self.gateway)))
                || self.pairingCode != previousCode
            self.status=data
            if first || reset {self.fields.removeAll();self.configure()}
            if first || reset || changed || redraw {self.render()}
        }
    }
    private func submit(_ route:String,_ values:Object,_ done:((Object)->Void)?=nil){
        guard !busy else{return}
        // A status read started before this mutation must not clear a newly issued code.
        statusRequest = nil
        busy=true;notice.stringValue=""
        owner?.call(route,values){[weak self] reply in
            guard let self else{return}
            self.busy=false
            if let error=reply["error"] as? String {
                self.notice.stringValue=serviceMessage(error)
                if self.pairingCode == .generating {
                    self.pairingCode = .failed
                    if self.page == 0 { self.render() }
                }
                return
            }
            if route != "revoke" { self.pairingCode = .idle }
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
        guard case let .active(_, expiry) = pairingCode else { return }
        let seconds = Int(ceil(expiry.timeIntervalSinceNow))
        if seconds <= 0 {
            pairingCode = .expired
            if page == 0 { render() }
        } else {
            timerText.stringValue = tr("有效期剩余 \(seconds) 秒", "Expires in \(seconds)s")
        }
    }
    private func pair(_ config:Object?=nil){
        guard !busy else { return }
        if config == nil {
            pairingCode = .generating
            render()
        }
        var body:Object=["mode":"existing","rotate":true,"apply":config != nil]
        body["config"]=config
        submit("pairing",body){[weak self] result in
            guard let self else{return}
            let formatter=ISO8601DateFormatter()
            formatter.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
            let date=result["expiresAt"] as? String ?? ""
            if let expiry = formatter.date(from: date) ?? ISO8601DateFormatter().date(from: date),
               let pin = result["pin"] as? String, !pin.isEmpty {
                self.pairingCode = .active(pin, expiry)
                self.tick()
            } else {
                self.pairingCode = .failed
            }
            if config != nil {
                self.addingDevice = true
                self.page = 0
            } else if self.page == 0 {
                self.render()
            }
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
        if choose{line.addArrangedSubview(ActionButton(tr("选择…","Choose…")){[weak self] in
            guard let window=self?.window else{return}
            let p=NSOpenPanel()
            p.beginSheetModal(for:window){if $0 == .OK{f.stringValue=p.url?.path ?? ""}}
        })}
        return line
    }
    private func value(_ key:String)->String{fields[key]?.stringValue ?? ""}
    private func apply(){
        guard hostValues.indices.contains(hosts.indexOfSelectedItem) else{notice.stringValue=tr("请选择局域网网卡","Select a network interface");return}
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
                else { notice.stringValue = tr("上次操作尚未完成，请稍后重试","An operation is in progress. Try again shortly.") }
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
                if self.page == 5 { self.notice.stringValue = serviceMessage(error) }
                self.populateAccountMenu(error)
                if action == "switch" {
                    let alert = NSAlert()
                    alert.messageText = tr("切换账号失败","Could not switch accounts")
                    alert.informativeText = serviceMessage(error)
                    alert.runModal()
                }
                return
            }
            if action == "login" {
                guard let raw = data["authUrl"] as? String, let url = URL(string:raw),
                      url.scheme == "https", url.host == "auth.openai.com", NSWorkspace.shared.open(url)
                else {
                    self.accounts("cancel")
                    self.notice.stringValue = tr("无法打开登录页面，请检查默认浏览器","Check your default browser and try signing in again.")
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
        alert.addButton(withTitle:tr("确认","Confirm"))
        alert.addButton(withTitle:tr("取消","Cancel"))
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
                let data = reply[id] as? Object ?? ["error":reply["error"] ?? tr("额度查询失败","Quota request failed")]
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
            message.toolTip = snapshot.error.map(serviceMessage)
            return [message]
        }
        return snapshot.windows.map { quotaLine($0,error:snapshot.error) }
    }

    private func quotaLine(_ quota: QuotaSnapshot.Window, error: String?) -> NSView {
        let title = quota.key == "weekly" ? tr("周额度","Weekly") : tr("5 小时额度","5-hour limit")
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
        bar.setAccessibilityLabel(title + tr("剩余"," remaining"))
        bar.setContentHuggingPriority(.defaultLow,for:.horizontal)
        bar.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let percent = label(tr("剩余 \(Int(remaining.rounded()))%","\(Int(remaining.rounded()))% left"),12,.medium)
        percent.font = .monospacedDigitSystemFont(ofSize:12,weight:.medium)
        percent.alignment = .right
        percent.widthAnchor.constraint(equalToConstant:72).isActive = true
        if remaining <= 20 { percent.textColor = remaining <= 5 ? .systemRed : .systemOrange }
        let reset = label("",12,.regular,.secondaryLabelColor)
        reset.alignment = .right
        reset.widthAnchor.constraint(equalToConstant:134).isActive = true
        if let error {
            reset.stringValue = tr("刷新失败，显示缓存","Cached · failed")
            reset.toolTip = serviceMessage(error)
        } else if let date = quota.reset {
            reset.stringValue = Self.resetText(date.timeIntervalSinceNow)
            reset.toolTip = DateFormatter.localizedString(from:date,dateStyle:.medium,timeStyle:.short)
            countdowns.append((reset,date))
        } else {
            reset.stringValue = tr("重置时间未知","No reset time")
        }
        return row(name,bar,percent,reset)
    }

    static func resetText(_ seconds:TimeInterval, compact:Bool = false) -> String {
        if seconds <= 0 { return tr("已到重置时间","Reset due") }
        if AppPreferences.english {
            let minutes = Int(ceil(seconds / 60))
            let hours = minutes / 60
            let duration: String
            if seconds < 60 { duration = "\(Int(ceil(seconds)))s" }
            else if hours >= 24 { duration = "\(hours/24)d \(hours%24)h" }
            else if hours > 0 { duration = "\(hours)h \(minutes%60)m" }
            else { duration = "\(minutes)m" }
            return (compact ? "In " : "Resets in ") + duration
        }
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
        alert.messageText = immediate ? tr("立即唤醒","Wake") : task == nil ? tr("添加唤醒任务","Add Wake Task") : tr("编辑唤醒任务","Edit Wake Task")
        alert.informativeText = immediate
            ? tr("每个选中账号将依次发送一次模型请求，可能消耗额度。不会切换默认账号或更改定时任务。","Each selected account will send one model request. This may use quota. Your default account and scheduled tasks will stay the same.")
            : tr("同一账号可加入多个任务。每个任务按 Mac 本地时间独立执行，每个选中账号都会发送一次模型请求，可能消耗额度。","Accounts can join multiple tasks. Each task follows the Mac’s local time and sends one model request per account, which may use quota.")
        alert.accessoryView = picker
        let submit = alert.addButton(withTitle:"")
        picker.selectionChanged = { [weak submit] count in
            submit?.isEnabled = count > 0
            submit?.title = (immediate ? tr("确认唤醒","Wake") : tr("保存任务","Save Task")) + tr("（\(count)）"," (\(count))")
        }
        picker.selectionChanged?(picker.ids.count)
        alert.addButton(withTitle:tr("取消","Cancel"))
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
        let add = ActionButton(tr("添加唤醒任务…","Add Wake Task…"),primary:true) { [weak self] in self?.showTaskEditor() }
        let wake = ActionButton(tr("立即唤醒…","Wake Now…")) { [weak self] in self?.showTaskEditor(immediate:true) }
        add.isEnabled = !loggingIn && !accountRows.isEmpty
        wake.isEnabled = add.isEnabled && !waking
        var content:[NSView] = [row(add,wake,NSView())]
        if accountRows.isEmpty { return content + [hint(tr("请先在「已保存账号」中添加账号。","Add an account in Saved Accounts first."))] }
        if loggingIn { content.append(hint(tr("请先完成或取消登录。","Finish or cancel sign-in first."))) }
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
        if wakeTasks.isEmpty { content.append(box([hint(tr("暂无定时任务。添加时可一次选择多个账号。","No scheduled tasks. You can select multiple accounts when adding a task."))])) }
        for task in wakeTasks {
            guard let id = task["id"] as? String, let name = task["name"] as? String,
                  let ids = task["ids"] as? [String], let plan = task["schedule"] as? Object else { continue }
            let paused = !(task["next"] is NSNumber)
            let remaining = task["remaining"] as? [String] ?? []
            let results = task["results"] as? [String:String] ?? [:]
            let busy = runningTask == id || !remaining.isEmpty
            let title = label(name,15,.semibold)
            title.toolTip = name
            let edit = ActionButton(tr("编辑…","Edit…")) { [weak self] in self?.showTaskEditor(task) }
            let toggle = ActionButton(paused ? tr("恢复","Resume") : tr("暂停","Pause")) { [weak self] in
                self?.accounts(paused ? "resumeTask" : "pauseTask",["taskId":id])
            }
            let remove = ActionButton(tr("删除","Delete")) { [weak self] in
                self?.confirmAction(tr("删除「\(name)」？","Delete “\(name)”?"),tr("仅删除此任务，保留所有账号和其他任务。","All accounts and other tasks will be kept."),"deleteTask",["taskId":id])
            }
            for button in [edit,toggle,remove] { button.isEnabled = !loggingIn && !busy }
            let status = busy ? tr("执行中","Running") : paused ? tr("已暂停","Paused") : tr("下次 ","Next ") + date(task["next"])
            let timing = label("\(WakeEditor.summary(plan))   ·   \(status)",13,.medium,
                               busy ? .controlAccentColor : .secondaryLabelColor)
            var details:[NSView] = [row(title,NSView(),edit,toggle,remove),timing]
            let last = date(task["last"])
            details.append(label(tr("\(ids.count) 个账号","Accounts · \(ids.count)") + (last.isEmpty ? "" : tr("   ·   最近执行 \(last)","   ·   Last run \(last)")),12,.medium,.secondaryLabelColor))
            for member in ids {
                let account = label(names[member] ?? tr("未知账号","Unknown account"),13)
                account.lineBreakMode = .byTruncatingMiddle
                account.toolTip = names[member]
                let active = runningTask == id && running == member
                let result = active ? tr("正在唤醒…","Waking…") : remaining.contains(member) ? tr("等待唤醒","Queued") : results[member]
                let line = row(account,NSView())
                if let result {
                    let color:NSColor = active ? .controlAccentColor : result == "唤醒成功" ? .systemGreen : .secondaryLabelColor
                    let message = label(serviceMessage(result),12,.medium,color)
                    message.toolTip = serviceMessage(result)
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
            let result = active ? tr("正在唤醒…","Waking…") : waiting ? tr("等待唤醒","Queued") : account["result"] as? String
            if let result {
                let when = waiting || active ? "" : date(account["manualAt"])
                manual.append(hint("\(name)\n\(when.isEmpty ? "" : when + "   ·   ")\(serviceMessage(result))"))
            }
        }
        if !manual.isEmpty { content += [label(tr("手动唤醒记录","Manual Wake History"),15,.semibold),box(manual)] }
        content.append(hint(tr("唤醒使用独立的临时会话，可能消耗额度。关闭设置窗口后仍按计划执行，退出应用后暂停。","Wake tasks use temporary sessions and may use quota. They continue when the window closes and pause when you quit the app.")))
        return content
    }

    private func accountViews() -> [NSView] {
        let count = wakeTasks.count
        let tabs = NSSegmentedControl(labels:[tr("已保存账号","Saved Accounts") + " · \(accountRows.count)",tr("唤醒任务","Wake Tasks") + " · \(count)"],
                                     trackingMode:.selectOne,target:self,action:#selector(changeAccountTab(_:)))
        tabs.segmentDistribution = .fillEqually
        tabs.selectedSegment = showingTasks ? 1 : 0
        tabs.controlSize = .large
        _ = ButtonHover(tabs)
        var content:[NSView] = [tabs]
        if let message = accountData["message"] as? String, !message.isEmpty { content.append(hint(serviceMessage(message))) }
        if showingTasks { return content + taskViews() }

        let login = loggingIn
        let warning = accountData["warning"] as? String
        let add = ActionButton(login ? tr("取消登录","Cancel Sign-In") : tr("添加账号…","Add Account…"),primary:!login) { [weak self] in
            self?.accounts(login ? "cancel" : "login")
        }
        add.isEnabled = !waking
        let refresh = ActionButton(readingQuota ? tr("正在读取额度…","Loading Quota…") : tr("刷新额度","Refresh Quota")) { [weak self] in
            self?.quotaDue.removeAll()
            self?.loadQuotas()
            self?.render()
        }
        refresh.isEnabled = !readingQuota && !login && !waking && !accountRows.isEmpty
        content.append(row(add,refresh,NSView()))
        if !accountRows.isEmpty {
            content.append(hint(tr("「立即唤醒」会用该账号发送一次模型请求，可能消耗额度。","Wake sends one model request using this account and may use quota.")))
        }
        if let warning { content.append(hint(serviceMessage(warning))) }
        if login {
            content.append(hint(tr("请在浏览器选择账号。也可以复制链接至无痕窗口登录，请勿分享链接。","Select an account in your browser or copy the link into a private window. Keep the link private.")))
            if let url = loginURL {
                content.append(row(ActionButton(tr("复制登录链接","Copy Sign-In Link")) {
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
        if accountRows.isEmpty && warning == nil && !login { content.append(hint(tr("未检测到本机 ChatGPT 登录，可添加账号。","No local ChatGPT sign-in found. Add an account to continue."))) }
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
                let badge = label(tr("● 已登录","● Active"),12,.semibold,green)
                badge.setContentCompressionResistancePriority(.required,for:.horizontal)
                header.addArrangedSubview(badge)
            }
            if needsLogin {
                let loginAgain = ActionButton(tr("重新登录…","Sign In…")) { [weak self] in self?.accounts("login") }
                loginAgain.isEnabled = !login && !waking
                header.addArrangedSubview(loginAgain)
            } else {
                let running = accountData["running"] as? String == id
                let wake = ActionButton(running ? tr("正在唤醒…","Waking…") : queued.contains(id) ? tr("等待唤醒","Queued") : tr("立即唤醒","Wake")) { [weak self] in
                    self?.accounts("wake",["id":id])
                }
                wake.isEnabled = !login && !waking
                wake.setAccessibilityLabel("\(wake.title) \(name)")
                header.addArrangedSubview(wake)
                if !active || replace {
                    let use = ActionButton(replace ? tr("应用新登录","Use Login") : tr("切换","Switch")) { [weak self] in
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
                let remove = ActionButton(tr("移除","Remove")) { [weak self] in
                    self?.confirmAction(tr("移除 \(name)？","Remove \(name)?"),tr("会删除本机登录副本，并从各任务中移除该账号。没有其他账号的任务会一并删除。","This removes the local login copy and the account from all tasks. Tasks with no remaining accounts will be deleted."),"remove",["id":id])
                }
                remove.isEnabled = !waking && !login
                header.addArrangedSubview(remove)
            }
            let details = box(needsLogin
                ? [header,hint(tr("未找到本地凭据。请重新登录同一账号，原唤醒任务会保留。","Local credentials missing. Sign in again with the same account to keep its tasks."))]
                : [header] + quotaLines(quotas[id] ?? QuotaSnapshot()),16)
            details.spacing = 10
            if active { details.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.09).cgColor }
            content.append(details)
        }
        content.append(hint(tr("登录凭据保存在本机私有目录中，未加密。请勿分享账号文件。","Credentials are stored unencrypted in a private folder on this Mac. Keep account files private.")))
        return content
    }

    // Use the native account capability. A browser settings token cannot
    // enable automatic sends. Ignore polls started before a switch change.
    private func autoContinue(_ enabled: Bool? = nil) {
        guard !autoSaving, enabled != nil || autoRequest == nil else { return }
        let request = UUID()
        autoRequest = request
        var input: Object = ["action":"autoContinue"]
        if let enabled {
            input["enabled"] = enabled
            autoSaving = true
            updateAutoMenu(saving: enabled)
        }
        owner?.call("accounts",input) { [weak self] reply in
            guard let self, self.autoRequest == request else { return }
            self.autoRequest = nil
            self.autoSaving = false
            let current = reply["enabled"] as? Bool
            let message = reply["message"] as? String ?? ""
            let pending = reply["pending"] as? Int ?? 0
            let changed = current != self.autoEnabled || message != self.autoMessage || pending != self.autoPending
            self.autoEnabled = current
            self.autoMessage = message
            self.autoPending = pending
            self.updateAutoMenu(error: reply["error"] as? String)
            guard self.page == AppPreferences.settingsPage else { return }
            if let error = reply["error"] as? String { self.notice.stringValue = serviceMessage(error) }
            if changed || enabled != nil { self.render() }
        }
    }

    @objc private func changeAutoContinue(_ sender: NSSwitch) {
        if page == AppPreferences.settingsPage { notice.stringValue = "" }
        sender.isEnabled = false
        autoContinue(sender.state == .on)
    }

    private func preferenceViews() -> [NSView] {
        func picker(_ title: String, _ options: [String], _ selected: Int, _ action: Selector) -> NSView {
            let popup = NSPopUpButton()
            popup.addItems(withTitles: options)
            popup.selectItem(at: selected)
            popup.target = self
            popup.action = action
            popup.setAccessibilityLabel(title)
            popup.widthAnchor.constraint(equalToConstant: 188).isActive = true
            _ = ButtonHover(popup)
            return row(label(title), NSView(), popup)
        }
        func toggleRow(_ title: String, _ enabled: Bool, _ action: Selector) -> NSView {
            let control = NSSwitch()
            control.state = enabled ? .on : .off
            control.target = self
            control.action = action
            control.setAccessibilityLabel(title)
            if action == #selector(changeAutoContinue(_:)) {
                control.isEnabled = autoEnabled != nil && !autoSaving
            }
            return row(label(title), NSView(), control)
        }
        let language = picker(tr("界面语言","Language"), ["简体中文","English"],
                              AppPreferences.english ? 1 : 0, #selector(changeLanguage(_:)))
        let order = AppPreferences.sidebarOrder
        let titles = names
        let start = picker(tr("默认页面","Default page"), order.map { titles[$0] },
                           order.firstIndex(of: AppPreferences.startPage) ?? 0, #selector(changeStartPage(_:)))
        let show = toggleRow(tr("启动时显示主界面","Show window on launch"),
                             AppPreferences.showAtLaunch, #selector(changeLaunchMode(_:)))
        let status = loginItem.status
        loginStatus = status
        let login = toggleRow(tr("开机自启动（登录 Mac 时）","Open at login"),
                              status == .enabled, #selector(changeLoginItem(_:)))
        var loginRows = [login]
        // On first launch macOS can return .notFound until the first registration.
        if status == .requiresApproval || loginFailure != nil {
            let message = status == .requiresApproval
                ? tr("请在系统设置中允许 Codex Remote 登录时启动。","Allow Codex Remote to open at login in System Settings.")
                : tr("无法更新登录项，请检查系统设置。","Could not update login items. Check System Settings.")
            let detail = hint(message)
            detail.toolTip = loginFailure
            loginRows.append(detail)
            loginRows.append(row(ActionButton(tr("打开登录项设置…","Open Login Items…")) {
                SMAppService.openSystemSettingsLoginItems()
            }, NSView()))
        }
        let resume = toggleRow(autoTitle, autoEnabled == true, #selector(changeAutoContinue(_:)))
        var general = [language, resume,
            hint(tr("仅为开启后因额度耗尽而停止的任务发送 continue，可能消耗额度。优先在后台发送，必要时会在 Mac 空闲时切换对话。",
                    "Sends continue for new quota failures. This uses quota and may switch chats when your Mac is idle."))]
        if autoEnabled == true && !autoMessage.isEmpty {
            let count = autoPending > 0 ? tr("待继续 \(autoPending) · ","Pending \(autoPending) · ") : ""
            general.append(hint(count + serviceMessage(autoMessage)))
        }
        let first = box(general,14)
        let startup = box([show, start,
            hint(tr("关闭显示选项后，可从菜单栏打开主界面。",
                    "When off, open the main window from the menu bar."))] + loginRows,14)
        first.spacing = 9
        startup.spacing = 9
        return [
            label(tr("通用","General"),16,.semibold), first,
            label(tr("启动","Startup"),16,.semibold), startup
        ]
    }

    @objc private func changeLanguage(_ sender: NSPopUpButton) {
        AppPreferences.english = sender.indexOfSelectedItem == 1
        owner?.installMenus()
        connectionGroup.stringValue = tr("连接","Overview")
        networkGroup.stringValue = tr("网络与安全","Network & Security")
        for (button, title) in zip(buttons, names) { button.rename(title) }
        all.title = tr("允许选择全部聊天","Allow all chats")
        requirePassword.title = tr("配对后还需密码登录","Require a password after pairing")
        tls.title = tr("使用 HTTPS","Use HTTPS")
        notice.stringValue = ""
        tick()
        render()
    }

    @objc private func changeStartPage(_ sender: NSPopUpButton) {
        AppPreferences.startPage = AppPreferences.sidebarOrder[sender.indexOfSelectedItem]
    }

    @objc private func changeLaunchMode(_ sender: NSSwitch) {
        AppPreferences.showAtLaunch = sender.state == .on
    }

    func refreshLoginItem() {
        if page == AppPreferences.settingsPage && loginStatus != loginItem.status {
            loginFailure = nil
            render()
        }
    }

    @objc private func changeLoginItem(_ sender: NSSwitch) {
        loginFailure = nil
        do {
            if sender.state == .off {
                try loginItem.unregister()
            } else if loginItem.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            } else {
                try loginItem.register()
                if loginItem.status == .notFound {
                    loginFailure = tr("未找到登录项","Login item not found")
                }
            }
        } catch {
            loginFailure = error.localizedDescription
        }
        render()
    }

    private func pairingCard(_ link: String, deviceCount: Int) -> NSView {
        var rows = [NSView]()
        if deviceCount > 0 {
            let count = tr("已配对 \(deviceCount) 台设备", deviceCount == 1 ? "1 device paired" : "\(deviceCount) devices paired")
            let devices = ActionButton(count + "  ›") { [weak self] in self?.go(1) }
            devices.isBordered = false
            devices.controlSize = .regular
            devices.font = .systemFont(ofSize: 16, weight: .semibold)
            devices.image = NSImage(systemSymbolName: "macbook.and.iphone", accessibilityDescription: nil)
            devices.imagePosition = .imageLeading
            devices.contentTintColor = .linkColor
            devices.setAccessibilityLabel(count)
            let title = addingDevice ? tr("收起", "Collapse") : tr("添加设备", "Add Device")
            let toggle = ActionButton(title, primary: !addingDevice) { [weak self] in
                guard let self else { return }
                self.addingDevice.toggle()
                if self.addingDevice && !self.pairingCode.isValid && !self.busy {
                    self.pair()
                } else {
                    self.render()
                }
            }
            toggle.image = NSImage(systemSymbolName: addingDevice ? "chevron.up" : "plus", accessibilityDescription: nil)
            toggle.imagePosition = .imageLeading
            toggle.setAccessibilityExpanded(addingDevice)
            rows.append(row(devices, NSView(), toggle))
        }
        if deviceCount == 0 || addingDevice {
            rows.append(pairingGuide(link, showTitle: deviceCount == 0))
        }
        let card = box(rows, 18)
        card.spacing = 8
        card.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.13).cgColor
        return card
    }

    private func pairingGuide(_ link: String, showTitle: Bool) -> NSView {
        func step(_ number: Int, _ symbol: String, _ text: String) -> NSView {
            let badge = settingsSymbol("\(number).circle.fill", size: 16)
            badge.contentTintColor = .systemBlue
            let icon = settingsSymbol(symbol, size: 14)
            for image in [badge, icon] {
                image.widthAnchor.constraint(equalToConstant: 20).isActive = true
                image.heightAnchor.constraint(equalToConstant: 20).isActive = true
                image.setAccessibilityElement(false)
            }
            let caption = label(text, 13)
            caption.setAccessibilityLabel("\(number). \(text)")
            let line = row(badge, icon, caption)
            line.spacing = 7
            return line
        }
        let steps = box([
            step(1, "wifi", tr("手机与 Mac 连接同一局域网", "Join your Mac’s network")),
            step(2, "qrcode.viewfinder", tr("用手机相机或 iOS 客户端扫码", "Scan with Camera or iOS app")),
            step(3, "number.square", tr("在手机上输入八位配对码", "Enter the 8-digit pairing code"))
        ], 0)
        steps.spacing = 8

        func generate(_ title: String) -> NSButton {
            ActionButton(title, primary: true) { [weak self] in self?.pair() }
        }
        let actions: NSStackView
        switch pairingCode {
        case .active(let pin, _):
            let code = label(pin)
            code.font = .monospacedDigitSystemFont(ofSize: 24, weight: .bold)
            code.isSelectable = true
            let activeCode = box([code, timerText], 0)
            activeCode.spacing = 2
            actions = row(activeCode, NSView())
            code.setContentCompressionResistancePriority(.required, for: .horizontal)
        case .generating:
            actions = row(hint(tr("正在生成配对码…", "Generating code…")), NSView())
        case .idle:
            actions = row(generate(tr("生成配对码", "Generate Code")), NSView())
        case .expired:
            actions = row(hint(tr("配对码已过期", "Code expired")), generate(tr("重新生成", "Regenerate")), NSView())
        case .failed:
            actions = row(generate(tr("重试", "Retry")), NSView())
        }

        var guide: [NSView] = [steps, actions]
        if showTitle { guide.insert(label(tr("连接手机", "Pair Phone"), 17, .semibold), at: 0) }
        let info = box(guide, 0)
        info.spacing = 12
        let qrSize: CGFloat = 138, inset: CGFloat = 10
        let image = qr(link, qrSize)
        image.setAccessibilityLabel(tr("手机配对二维码", "Phone pairing QR code"))
        let pad = box([image], inset)
        pad.layer?.backgroundColor = NSColor.white.cgColor
        let body = row(info, pad)
        info.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -(qrSize + 2 * inset + body.spacing)).isActive = true
        return body
    }

    private func render(){
        countdowns.removeAll()
        let devices=gateway["devices"] as? [Object] ?? []
        title.stringValue=names[page]
        state.stringValue=running ? tr("●  服务运行中","●  Running"):tr("●  服务未开启","●  Stopped")
        state.textColor=running ? .systemGreen:.secondaryLabelColor
        for (i, button) in buttons.enumerated() { button.select(i == page) }
        let c=status["config"] as? Object ?? [:], t=status["webTls"] as? Object ?? [:]
        footer.stringValue="\(c["name"] ?? tr("我的 Mac","My Mac"))\nCodex Remote \(status["version"] ?? "")"
        let useTLS=t["enabled"] as? Bool == true
        let heading:(String)->NSTextField={label($0,16,.semibold)}
        var content=[NSView]()
        switch page{
        case AppPreferences.settingsPage:
            state.stringValue = tr("仅限本机","This Mac only")
            state.textColor = .secondaryLabelColor
            content = preferenceViews()
        case 5:
            state.stringValue = tr("仅限本机","This Mac only")
            state.textColor = .secondaryLabelColor
            content = accountViews()
        case 0:
            if running,let address=gateway["webAddress"] as? String{
                let link = gateway["pairingURL"] as? String ?? address
                let pair = pairingCard(link, deviceCount: devices.count)
                let url=label(address,13,.medium)
                url.isSelectable=true
                let details = box([
                    row(label(tr("网页地址","Web address")),NSView(),url,ActionButton(tr("复制","Copy")){NSPasteboard.general.clearContents();NSPasteboard.general.setString(address,forType:.string)}),
                    row(label(tr("配对链接","Pairing link")),NSView(),ActionButton(tr("复制链接","Copy Link")){NSPasteboard.general.clearContents();NSPasteboard.general.setString(link,forType:.string)}),
                    row(label(tr("访问密码","Password")),NSView(),ActionButton(password ? tr("已开启  ›","On  ›"):tr("未开启  ›","Off  ›")){[weak self] in self?.go(3)}),
                    row(label(tr("网页协议","Web Protocol")),NSView(),ActionButton(useTLS ? "HTTPS  ›":"HTTP  ›"){[weak self] in self?.go(4)})],16)
                details.spacing = 10
                content=[pair,heading(tr("连接信息","Connection Details")),details,
                    row(hint(tr("关闭窗口后，服务仍在菜单栏运行。","The service stays on when you close this window.")),NSView(),ActionButton(tr("停止服务","Stop Service")){[weak self] in self?.submit("stop",[:])})]
            }else{
                let icon=NSImageView()
                icon.image=NSImage(contentsOfFile:"mac/settings/brand.svg")
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.heightAnchor.constraint(equalToConstant:76).isActive=true
                let h=heading(tr("远程连接未开启","Remote access is off")),p=hint(tr("选择 Mac 的网络接口，即可连接手机。","Select a network interface to connect your phone."))
                h.alignment = .center;p.alignment = .center
                let button=ActionButton(tr("前往局域网设置","Open Network Settings"),primary:true){[weak self] in self?.go(2)}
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
                let device = box([label(d["name"] as? String ?? tr("设备","Device")),lastSeen],0)
                device.spacing = 4
                let status = label(online ? tr("在线","Online"):tr("离线","Offline"),12,.medium,online ? .systemGreen:.secondaryLabelColor)
                status.setContentCompressionResistancePriority(.required,for:.horizontal)
                let revoke = ActionButton(tr("撤销","Revoke")) { [weak self] in self?.submit("revoke",["id":key]) }
                rows.append(row(contentSymbol("iphone.gen3", size: 20),device,NSView(),status,revoke))
            }
            if rows.isEmpty{rows.append(hint(running ? tr("暂无已配对设备","No paired devices"):tr("开启服务后可管理已配对设备","Start the service to manage paired devices.")))}
            content=[heading(tr("已配对设备","Paired Devices") + " · \(devices.count)"),box(rows),hint(tr("撤销授权后，该设备必须重新配对才能访问这台 Mac。","Revoked devices must pair again to access this Mac.")),heading(tr("桌面会话","Desktop Session")),box([label(desktopState(gateway))])]
        case 2:
            var rows:[NSView]=[row(label(tr("网卡","Interface")),hosts,ActionButton(tr("刷新","Refresh")){[weak self] in self?.updateHosts(nil)}),field("webPort",tr("网页端口","Web port"),String(c["webPort"] as? Int ?? 47832)),row(ActionButton(advanced ? tr("▾ 高级设置","▾ Advanced"):tr("▸ 高级设置","▸ Advanced")){[weak self] in self?.advanced.toggle();self?.render()},NSView())]
            if advanced{
                rows += [field("port",tr("网关端口","Gateway port"),String(c["port"] as? Int ?? 9443)),field("name",tr("电脑名称","Mac name"),c["name"] as? String ?? "Mac"),field("binary",tr("Codex 路径","Codex path"),c["codexBinary"] as? String ?? "",tr("自动检测","Automatic")),all]
                if all.state == .off {rows.append(field("ids",tr("授权聊天 ID","Chat IDs"),(c["threads"] as? [Object] ?? []).compactMap{$0["id"] as? String}.joined(separator:" "),tr("用空格分隔","Separate with spaces")))}
            }
            rows.append(hint(tr("启动时会尝试恢复上次使用的地址。HTTP 会明文传输数据，请仅在可信的私人网络中使用。","At launch, the app tries to reuse the last address. HTTP sends data in plain text. Use only on trusted private networks.")))
            rows.append(row(ActionButton(running ? tr("应用设置并生成新码","Apply and Generate Code"):tr("启用局域网访问","Enable LAN Access"),primary:true){[weak self] in self?.apply()},NSView()))
            content=[row(contentSymbol("wifi", size: 17),heading(tr("网络接口","Network Interface")),NSView()),hint(tr("选择手机所在网络的 Wi-Fi 或以太网地址。","Choose a Wi-Fi or Ethernet address on the same network as your phone.")),box(rows)]
        case 3:
            var rows:[NSView]=[requirePassword,hint(password ? tr("已开启 · 更改密码后所有浏览器需要重新登录。","Enabled. Changing the password signs out all browsers."):tr("未开启 · 当前仅需设备配对。","Off. Only device pairing is required."))]
            if requirePassword.state == .on{
                rows += [field("password",tr("访问密码","Password"),"",tr("至少 12 个字符","At least 12 characters")),field("password2",tr("确认密码","Confirm"),"",tr("再次输入","Repeat password")),field("origin",tr("公网地址","Public URL"),status["publicOrigin"] as? String ?? "",tr("可选，填写 HTTP 或 HTTPS 地址","Optional HTTP or HTTPS URL")),hint(tr("保存会重启服务。HTTP 会明文传输密码。请勿直接映射局域网或管理端口。","Saving restarts the service. HTTP sends passwords in plain text. Do not expose LAN or management ports directly."))]
            }
            if password || requirePassword.state == .on{
                rows.append(row(ActionButton(requirePassword.state == .off ? tr("确认关闭访问密码","Disable Password"):tr("保存访问密码","Save Password"),primary:true){[weak self] in
                    guard let self else{return}
                    if self.requirePassword.state == .off{self.submit("password",["action":"disable"]);return}
                    guard self.value("password")==self.value("password2") else{self.notice.stringValue=tr("两次输入的密码不一致","Passwords do not match");return}
                    self.submit("password",["action":"set","password":self.value("password"),"origin":self.value("origin")])
                },NSView()))
            }
            content=[row(contentSymbol("lock", size: 18),heading(tr("二次验证","Password Verification")),NSView()),hint(tr("开启后，已配对的设备也需要密码才能访问聊天。","Require a password to access chats on paired devices.")),box(rows)]
        default:
            var rows:[NSView]=[tls,hint(useTLS ? tr("当前使用 HTTPS · 证书由你自行管理","HTTPS enabled. You manage the certificate."):tr("当前使用 HTTP · 密码、配对凭据及聊天内容会明文传输。","HTTP sends passwords, pairing credentials and chats in plain text."))]
            if tls.state == .on{
                rows += [field("cert",tr("PEM 证书链","PEM chain"),t["cert"] as? String ?? "",choose:true),field("key",tr("PEM 私钥","PEM key"),t["key"] as? String ?? "",choose:true),field("domain",tr("证书域名","Domain"),t["domain"] as? String ?? "",tr("可选，不含协议或端口","Optional, without protocol or port"))]
                if let cert=gateway["webFingerprint"] as? String{let detail=hint("SHA-256  "+cert);detail.isSelectable=true;rows.append(detail)}
            }
            rows.append(row(ActionButton(tr("应用网页协议","Apply Web Protocol"),primary:true){[weak self] in
                guard let self else{return}
                self.submit("web-tls",["enabled":self.tls.state == .on,"cert":self.value("cert"),"key":self.value("key"),"domain":self.value("domain")])
            },NSView()))
            content=[row(contentSymbol("checkmark.shield", size: 18),heading(tr("网页协议","Web Protocol")),NSView()),hint(tr("更换协议或域名后，请用新地址重新配对。","Pair again using the new address after changing the protocol or domain.")),box(rows)]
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
    private static var days: [String] { [tr("周日","Sunday"),tr("周一","Monday"),tr("周二","Tuesday"),tr("周三","Wednesday"),tr("周四","Thursday"),tr("周五","Friday"),tr("周六","Saturday")] }
    private static let kinds = ["off","daily","weekly","interval"]
    init(_ schedule:Object) {
        super.init(frame:NSRect(x:0,y:0,width:300,height:84))
        mode.addItems(withTitles:[tr("关闭","Off"),tr("每天","Daily"),tr("每周","Weekly"),tr("固定间隔","Interval")])
        mode.selectItem(at:Self.kinds.firstIndex(of:schedule["kind"] as? String ?? "") ?? 0)
        weekday.addItems(withTitles:Self.days)
        weekday.selectItem(at:schedule["day"] as? Int ?? 1)
        hours.addItems(withTitles:(1...168).map{Self.interval($0)})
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
    private static func interval(_ h: Int) -> String {
        tr("每 \(h) 小时", h == 1 ? "Hourly" : "Every \(h) hours")
    }
    static func summary(_ schedule:Object) -> String {
        if let h = schedule["hours"] as? Int { return interval(h) }
        let day = schedule["day"] as? Int
        let frequency = day.flatMap { days.indices.contains($0) ? tr("每","Every ") + days[$0] : nil } ?? tr("每天","Daily")
        return frequency + " " + (schedule["time"] as? String ?? "")
    }
}

final class WakePicker: NSView {
    let editor: WakeEditor?
    let name = NSTextField()
    private var choices = [(String,NSButton)]()
    var ids: [String] { choices.compactMap { $0.1.state == .on ? $0.0 : nil } }
    var selectionChanged: ((Int)->Void)?
    private let all = NSButton(checkboxWithTitle:tr("全选","Select All"),target:nil,action:nil)

    init(_ accounts:[Object], immediate:Bool, task:Object? = nil) {
        let selected = Set(task?["ids"] as? [String] ?? [])
        editor = immediate ? nil : WakeEditor(task?["schedule"] as? Object ?? ["kind":"daily","time":"08:00"])
        let rows = CGFloat(accounts.count) * 30
        let height = min(120,rows)
        super.init(frame:NSRect(x:0,y:0,width:340,height:height + (immediate ? 32 : 158)))
        let offset:CGFloat = immediate ? 0 : 88
        if let editor {
            name.frame = NSRect(x:0,y:height+126,width:340,height:26)
            name.placeholderString = tr("任务名称（留空自动命名）","Task name (optional)")
            name.stringValue = task?["name"] as? String ?? ""
            name.setAccessibilityLabel(tr("任务名称","Task name"))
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
            message.toolTip = snapshot.error.map(serviceMessage)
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
        let caption = label(width > 100 ? title + tr("额度"," quota") : title,11,.medium,.secondaryLabelColor)
        caption.frame = NSRect(x:0,y:34,width:width-42,height:16)
        percent.frame = NSRect(x:width-42,y:34,width:42,height:16)
        percent.font = .monospacedDigitSystemFont(ofSize:11,weight:.medium)
        percent.alignment = .right
        bar.style = .bar
        bar.isIndeterminate = false
        bar.controlSize = .small
        bar.maxValue = 100
        bar.frame = NSRect(x:0,y:20,width:width,height:12)
        bar.setAccessibilityLabel(title + tr("剩余额度"," remaining"))
        reset.frame = NSRect(x:0,y:0,width:width,height:15)
        reset.font = .monospacedDigitSystemFont(ofSize:10,weight:.regular)
        [caption,percent,bar,reset].forEach { addSubview($0) }
    }
    required init?(coder:NSCoder) { fatalError() }

    func update(_ quota: QuotaSnapshot.Window, error: String?) {
        resetAt = error == nil ? quota.reset : nil
        if let error {
            reset.stringValue = tr("刷新失败 · 缓存","Cached · error")
            reset.toolTip = serviceMessage(error)
        } else if let resetAt {
            reset.toolTip = DateFormatter.localizedString(from:resetAt,dateStyle:.medium,timeStyle:.short)
            updateCountdown()
        } else {
            reset.stringValue = tr("重置时间未知","No reset time")
            reset.toolTip = nil
        }
        let value = quota.remaining
        bar.doubleValue = value
        bar.needsDisplay = true
        percent.stringValue = "\(Int(value.rounded()))%"
        percent.textColor = value < 20 ? MenuQuotaBar.color(for:value) : .labelColor
        toolTip = error.map(serviceMessage) ?? tr("剩余 ","Remaining ") + percent.stringValue
    }

    func updateCountdown(now:Date = Date()) {
        guard let resetAt else { return }
        let text = Settings.resetText(resetAt.timeIntervalSince(now), compact:true)
        if reset.stringValue != text { reset.stringValue = text }
    }
}

extension Settings: NSMenuDelegate {
    func autoContinueMenuItem() -> NSMenuItem {
        let title = autoTitle
        let entry = NSMenuItem(title:title,action:nil,keyEquivalent:"")
        let heading = label(title,13,.medium)
        let control = NSSwitch()
        control.controlSize = .small
        control.sizeToFit()
        let rowWidth = max(268, ceil(heading.intrinsicContentSize.width) + control.frame.width + 36)
        let view = NSView(frame:NSRect(x:0,y:0,width:rowWidth,height:48))
        control.setFrameOrigin(NSPoint(x:view.bounds.width - 14 - control.frame.width,
                                      y:floor((view.bounds.height - control.frame.height)/2)))
        control.autoresizingMask = [.minXMargin]
        control.target = self
        control.action = #selector(changeAutoContinue(_:))
        control.setAccessibilityLabel(title)
        let detail = label("",11,.regular,.secondaryLabelColor)
        let width = control.frame.minX - 22
        heading.frame = NSRect(x:14,y:23,width:width,height:18)
        detail.frame = NSRect(x:14,y:6,width:width,height:16)
        for field in [heading,detail] {
            field.autoresizingMask = [.width]
            view.addSubview(field)
        }
        view.addSubview(control)
        entry.view = view
        menuAutoSwitch = control
        menuAutoDetail = detail
        updateAutoMenu()
        return entry
    }

    private func updateAutoMenu(saving: Bool? = nil, error: String? = nil) {
        guard let control = menuAutoSwitch, let detail = menuAutoDetail else { return }
        control.state = (saving ?? autoEnabled) == true ? .on : .off
        control.isEnabled = autoEnabled != nil && !autoSaving
        detail.textColor = error == nil ? .secondaryLabelColor : .systemRed
        if let error {
            detail.stringValue = serviceMessage(error)
        } else if autoSaving {
            detail.stringValue = tr("正在保存…","Saving…")
        } else if let autoEnabled {
            let count = autoPending > 0 ? tr("待继续 \(autoPending) · ","Pending \(autoPending) · ") : ""
            detail.stringValue = autoEnabled
                ? count + (autoMessage.isEmpty ? tr("已开启","On") : serviceMessage(autoMessage))
                : tr("自动发送 continue，可能消耗额度","Sends continue and may use quota")
        } else {
            detail.stringValue = tr("正在读取…","Loading…")
        }
        detail.toolTip = detail.stringValue
        control.setAccessibilityHelp(detail.stringValue)
    }

    func menuWillOpen(_ menu:NSMenu) {
        openAccountMenu = menu
        autoContinue()
        menuTimer?.invalidate()
        let timer = Timer(fire:Date().addingTimeInterval(1),interval:1,repeats:true) { [weak self] _ in
            guard let self else { return }
            let now = Date()
            for group in self.menuQuotas.values {
                group.meters.forEach { $0.updateCountdown(now:now) }
            }
            self.loadQuotas()
            if self.autoEnabled == true { self.autoContinue() }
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
        let title = tr("切换到 \(name)？","Switch to \(name)?")
        let detail = tr("切换成功后会自动退出并重新打开正在运行的 Codex 桌面应用（含集成 Codex 的 ChatGPT）。请先保存工作并等待任务完成。","Switching restarts the running Codex desktop app, including ChatGPT with Codex. Save your work and wait for tasks to finish first.")
        if !fromMenu {
            confirmAction(title,detail,"switch",["id":id])
            return
        }
        NSApp.activate(ignoringOtherApps:true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle:tr("切换","Switch"))
        alert.addButton(withTitle:tr("取消","Cancel"))
        alert.enableButtonHover()
        if alert.runModal() == .alertFirstButtonReturn { accounts("switch",["id":id]) }
    }

    private func populateAccountMenu(_ error:String? = nil, refreshing:Bool = false) {
        guard let menu = openAccountMenu else { return }
        while let first = menu.items.first, !first.isSeparatorItem { menu.removeItem(at:0) }
        menuQuotas.removeAll()
        let warning = error ?? accountData["warning"] as? String
        if accountRows.isEmpty || warning != nil {
            let message = warning ?? (accountData["rows"] == nil ? tr("正在读取账号…","Loading accounts…") : tr("暂无已保存账号","No saved accounts"))
            menu.insertItem(withTitle:serviceMessage(message),action:nil,keyEquivalent:"",at:0)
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
            let title = label(pending ? tr("当前 · ","Current · ") + display : display,13,.semibold)
            title.lineBreakMode = .byTruncatingMiddle
            title.toolTip = display
            title.frame = NSRect(x:14,y:64,width:240,height:19)
            view.addSubview(title)
            if needsLogin {
                let hint = label(tr("请重新登录此账号","Sign in again"),12,.regular,.secondaryLabelColor)
                hint.frame = NSRect(x:14,y:25,width:158,height:18)
                view.addSubview(hint)
            } else {
                let group = MenuQuotaGroup(frame:NSRect(x:14,y:8,width:174,height:51))
                view.addSubview(group)
                menuQuotas[id] = group
                group.update(quotas[id] ?? QuotaSnapshot())
            }
            if active && !pending && !needsLogin {
                let badge = label(tr("● 当前","● Active"),12,.semibold,.systemGreen)
                badge.alignment = .center
                badge.frame = NSRect(x:198,y:25,width:60,height:18)
                view.addSubview(badge)
            } else {
                let button = ActionButton(needsLogin ? tr("重新登录…","Sign In…") : pending ? tr("应用","Apply") : tr("切换","Switch")) { [weak self, weak menu] in
                    menu?.cancelTracking()
                    DispatchQueue.main.async {
                        if needsLogin {
                            guard let self else { return }
                            self.owner?.show()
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
                if pending && !needsLogin { button.toolTip = tr("应用新登录","Use Login") }
                button.isEnabled = !refreshing && (needsLogin || warning == nil) && !loggingIn && !waking && pendingAction == nil
                view.addSubview(button)
            }
            entry.view = view
            menu.insertItem(entry,at:0)
        }
    }
}
