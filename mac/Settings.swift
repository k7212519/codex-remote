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
    private let count=label("",12,.medium,.secondaryLabelColor)
    private let timerText=label("",12,.regular,.secondaryLabelColor)
    private let names=["远程连接","配对设备","局域网","访问密码","网页 HTTPS"]
    private var buttons=[ActionButton]()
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
        logo.image=NSImage(contentsOfFile:"mac/settings/brand.svg")
        logo.imageScaling = .scaleProportionallyUpOrDown
        side.addSubview(logo)
        let brand=label("Codex Remote",17,.semibold)
        side.addSubview(brand)
        // NSVisualEffectView has a bottom-left origin.
        func place(_ v:NSView,_ x:CGFloat,_ top:CGFloat,_ w:CGFloat,_ h:CGFloat){
            v.frame=NSRect(x:x,y:side.bounds.height-top-h,width:w,height:h)
            v.autoresizingMask=[.minYMargin]
            side.addSubview(v)
        }
        side.frame=NSRect(x:0,y:0,width:sideWidth,height:bounds.height)
        place(logo,16,43,42,42)
        place(brand,61,52,sideWidth-67,24)
        brand.autoresizingMask=[.minYMargin,.width]
        place(label("连接",12,.medium,.secondaryLabelColor),23,103,120,19)
        place(label("网络与安全",12,.medium,.secondaryLabelColor),23,228,130,19)
        let icons=["dot.radiowaves.left.and.right","iphone","wifi","lock.fill","shield.fill"]
        let colors:[NSColor]=[.systemBlue,.systemPurple,.systemTeal,.systemOrange,.systemGreen]
        for i in names.indices{
            let y:CGFloat=[130,174,255,299,343][i]
            let button=ActionButton(""){[weak self] in self?.go(i)}
            button.setAccessibilityLabel(names[i])
            button.isBordered=false
            button.wantsLayer=true
            button.layer?.cornerRadius=10
            place(button,12,y,sideWidth-24,40)
            button.autoresizingMask=[.minYMargin,.width]
            let icon=symbol(icons[i],colors[i])
            icon.frame=NSRect(x:10,y:7,width:26,height:26)
            let text=label(names[i],14,.medium)
            text.frame=NSRect(x:46,y:10,width:100,height:20)
            button.addSubview(icon)
            button.addSubview(text)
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
        if page != n {fields.removeAll();advanced=false}
        page=n;notice.stringValue=""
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
    func refresh(_ reset:Bool=false){
        guard !fetching,!busy else{return}
        fetching=true
        owner?.call("status"){[weak self] data in
            guard let self else{return}
            self.fetching=false
            if let error=data["error"] as? String{self.notice.stringValue=error;return}
            let first=self.status.isEmpty
            let changed=self.running != ((data["gateway"] as? Object)?["running"] as? Bool == true)
            let next=data["gateway"] as? Object ?? [:]
            let redraw=next["webAddress"] as? String != self.gateway["webAddress"] as? String || self.page==1 || (next["pinAvailable"] as? Bool != true && !self.pin.isEmpty)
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
    private func render(){
        let devices=gateway["devices"] as? [Object] ?? []
        title.stringValue=names[page]
        state.stringValue=running ? "●  服务运行中":"●  服务未开启"
        state.textColor=running ? .systemGreen:.secondaryLabelColor
        for (i,b) in buttons.enumerated(){b.layer?.backgroundColor=i==page ? NSColor.controlBackgroundColor.cgColor:NSColor.clear.cgColor}
        let c=status["config"] as? Object ?? [:], t=status["webTls"] as? Object ?? [:]
        footer.stringValue="\(c["name"] ?? "我的 Mac")\nCodex Remote \(status["version"] ?? "")"
        let useTLS=t["enabled"] as? Bool == true
        let heading:(String)->NSTextField={label($0,16,.semibold)}
        var content=[NSView]()
        switch page{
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
            let ready=(gateway["chats"] as? [Object] ?? []).contains{$0["ready"] as? Bool == true}
            if rows.isEmpty{rows.append(hint(running ? "暂无已配对设备":"开启服务后可管理已配对设备"))}
            content=[heading("已配对设备 · \(devices.count)"),box(rows),hint("撤销授权后，该设备必须重新配对才能访问这台 Mac。"),heading("桌面会话"),box([label(ready ? "桌面会话已就绪":running ? "尚未连接实时桌面会话":"服务已停止")])]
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
        document.scroll(.zero)
    }
}
