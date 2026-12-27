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
            for i in 0...4{
                panel.go(i)
                panel.layoutSubtreeIfNeeded()
                let brand=views(panel).compactMap{$0 as? NSTextField}.first{$0.stringValue=="Codex Remote"}!
                precondition(brand.frame.width >= brand.intrinsicContentSize.width, "Truncated app name")
                let scroll=panel.subviews.compactMap{$0 as? NSScrollView}.first!
                precondition(scroll.documentView!.frame.width<=scroll.contentSize.width)
                precondition(scroll.frame.maxX<=size.width)
            }
        }
        click("远程连接")
        click("停止服务")
        precondition(menu.routes==["pairing","pairing","revoke","web-tls","stop"])
        print("AppKit settings smoke passed")
    }
}
