// In-memory manager so exercising all controls never touches the user's LAN.
import AppKit
typealias Object = [String:Any]
final class Menu {
    var running=false
    var routes=[String]()
    func call(_ route:String,_ completion:@escaping(Object)->Void){
        completion(["gateway":["running":running,"pinAvailable":running,
            "webAddress":"http://192.168.0.1:47832","devices":[["name":"测试设备","id":"fixture"]]],
            "addresses":[["name":"en0","address":"192.168.0.1"]],
            "version":"test"])
    }
    func call(_ route:String,_ input:Object,_ completion:@escaping(Object)->Void){
        if route=="accounts" {
            let account:Object = ["label":"name@example.test · plus · account","id":"mock","active":true,
                "schedule":["kind":"interval","hours":5],"next":1900000000.0]
            completion(["current":"name@example.test","rows":[account]])
            return
        }
        routes.append(route)
        if route=="pairing"{running=true}
        if route=="stop"{running=false}
        completion(["pin":"00000000","expiresAt":ISO8601DateFormatter().string(from:Date().addingTimeInterval(300))])
    }
}
@main enum SettingsSmoke {
    static func views(_ v:NSView)->[NSView]{[v]+v.subviews.flatMap(views)}
    static func main(){
        _=NSApplication.shared
        let menu=Menu()
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:890,height:604),styleMask:[.titled,.resizable,.fullSizeContentView],backing:.buffered,defer:false)
        let panel=Settings(frame:window.contentView!.bounds)
        window.contentView!.addSubview(panel)
        panel.owner=menu
        panel.refresh()
        func click(_ title:String){
            let button=views(panel).compactMap{$0 as? NSButton}.first{$0.title==title || $0.accessibilityLabel()==title}
            precondition(button != nil,title)
            button!.performClick(nil)
            panel.layoutSubtreeIfNeeded()
        }
        click("前往局域网设置")
        click("▸ 高级设置")
        click("启用局域网访问")
        click("生成配对码")
        click("配对设备")
        click("撤销")
        click("访问密码")
        click("配对后还需密码登录")
        click("网页 HTTPS")
        click("使用 HTTPS")
        click("应用网页协议")
        for size in [NSSize(width:690,height:490),NSSize(width:890,height:604)]{
            panel.frame.size=size
            for i in 0...5{
                panel.go(i)
                panel.layoutSubtreeIfNeeded()
                let symbols = views(panel).compactMap { $0 as? NSImageView }.filter { $0.identifier?.rawValue == "sidebarSymbol" }
                precondition(symbols.count == 6)
                for icon in symbols {
                    precondition(icon.symbolConfiguration != nil && icon.image?.isValid == true)
                    precondition(icon.superview!.bounds.contains(icon.frame) && icon.frame.width > 0)
                }
                let brand=views(panel).compactMap{$0 as? NSTextField}.first{$0.stringValue=="Codex Remote"}!
                let logo=views(panel).compactMap{$0 as? NSImageView}.first{$0.identifier?.rawValue=="sidebarAppIcon"}!
                precondition(logo.image?.isValid == true, "Missing app icon")
                precondition(logo.superview === brand.superview && logo.frame.maxX < brand.frame.minX)
                precondition(abs(logo.frame.midY-brand.frame.midY)<=0.5)
                precondition(brand.frame.maxX <= brand.superview!.bounds.width-12)
                precondition(brand.frame.width >= brand.intrinsicContentSize.width, "Truncated app name")
                let scroll=panel.subviews.compactMap{$0 as? NSScrollView}.first!
                precondition(scroll.documentView!.frame.width<=scroll.contentSize.width)
                precondition(scroll.frame.maxX<=size.width)
                if i == 5 {
                    for title in ["添加账号…","保存当前账号","当前账号","定时唤醒…","立即唤醒","移除"] {
                        let button = views(panel).compactMap{$0 as? NSButton}.first{$0.title==title}!
                        let rect = button.convert(button.bounds,to:scroll.documentView)
                        precondition(rect.minX >= 0 && rect.maxX <= scroll.contentSize.width && rect.width > 0, title)
                    }
                }
            }
        }
        for schedule:Object in [["kind":"daily","time":"08:30"],["kind":"weekly","time":"23:59","day":0],["kind":"interval","hours":5]] {
            let editor = WakeEditor(schedule)
            precondition(NSDictionary(dictionary:schedule).isEqual(to:editor.value() as! Object))
        }
        precondition(WakeEditor([:]).value() is NSNull)
        click("远程连接")
        click("停止服务")
        precondition(menu.routes==["pairing","pairing","revoke","web-tls","stop"])
        print("AppKit settings smoke passed")
    }
}
