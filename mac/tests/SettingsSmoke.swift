// In-memory manager so exercising all controls never touches the user's LAN.
import AppKit
typealias Object = [String:Any]
final class Menu {
    var switches = [String]()
    var wakes = [String]()
    var restarts = 0
    func restartDesktopAfterSwitch() { restarts += 1 }
    let accounts:[Object] = [
        ["label":"name@example.test · plus · abcdef","id":"mock","active":true],
        ["label":"a-longer-email-address@example.test · pro · bcdefg","id":"other","active":false]
    ]
    let tasks:[Object] = [
        ["name":"早间唤醒","id":"morning","ids":["mock","other"],"schedule":["kind":"interval","hours":5],
         "next":1900000000.0,"last":1899990000.0,"results":["mock":"唤醒成功","other":"唤醒失败"]],
        ["name":"夜间唤醒","id":"evening","ids":["mock"],"schedule":["kind":"daily","time":"21:00"],"next":NSNull()]
    ]
    var accountState = Object()
    var reads = [String]()
    var pendingQuota: (() -> Void)?
    var delayQuota = false
    var failQuota = false
    var quotaOverrides = [String:Object]()
    var remaining = 82.0
    var running=false
    var routes=[String]()
    func call(_ route:String,_ completion:@escaping(Object)->Void){
        completion(["gateway":["running":running,"pinAvailable":running,
            "webAddress":"http://192.168.0.1:47832",
            "pairingURL":"http://192.168.0.1:47832/#remote=192.168.0.1:9443&sha256="+String(repeating:"a",count:64),
            "fingerprint":String(repeating:"a",count:64),"devices":[["name":"测试设备","id":"fixture"]]],
            "addresses":[["name":"en0","address":"192.168.0.1"]],
            "version":"test"])
    }
    func call(_ route:String,_ input:Object,_ completion:@escaping(Object)->Void){
        if route=="accounts" {
            if input["action"] as? String == "switch" {
                let id = input["id"] as! String
                switches.append(id)
                var rows = accounts
                for i in rows.indices { rows[i]["active"] = rows[i]["id"] as? String == id }
                completion(["rows":rows,"tasks":tasks])
            } else if input["action"] as? String == "wake" {
                let id = input["id"] as! String
                precondition(input.count == 2)
                wakes.append(id)
                accountState = ["running":id]
                completion(["rows":accounts,"tasks":tasks,"running":id])
            } else if input["action"] as? String == "quota" {
                let ids = input["ids"] as! [String]
                if !accountState.keys.contains("rows") { precondition(ids == ["mock","other"]) }
                reads.append(contentsOf:ids)
                if failQuota { completion(["error":"模拟超时"]); return }
                let now = floor(Date().timeIntervalSince1970)
                var reply = Object()
                for id in ids {
                    reply[id] = quotaOverrides[id] ?? ["fiveHour":["remainingPercent":id == "mock" ? remaining : 12.0,"resetsAt":now+5400],
                                 "weekly":["remainingPercent":46.0,"resetsAt":now+320000]]
                }
                if delayQuota {
                    pendingQuota = { completion(reply) }
                } else {
                    completion(reply)
                }
            } else { completion(accountState.merging(["rows":accounts,"tasks":tasks]) { current,_ in current }) }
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
        let reply:Object = ["rows":menu.accounts]
        precondition(Settings.completedSwitch("switch",["id":"mock"],reply))
        precondition(!Settings.completedSwitch("list",["id":"mock"],reply))
        precondition(!Settings.completedSwitch("switch",["id":"other"],reply))
        precondition(!Settings.completedSwitch("switch",["id":"mock"],["error":"failed","rows":menu.accounts]))
        precondition(!Settings.completedSwitch("switch",["id":"mock"],["rows":[["id":"mock","active":true,"pending":true]]]))
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:890,height:604),styleMask:[.titled,.resizable,.fullSizeContentView],backing:.buffered,defer:false)
        let panel=Settings(frame:window.contentView!.bounds)
        window.contentView!.addSubview(panel)
        window.setFrameOrigin(NSPoint(x:-3000,y:0))
        panel.owner=menu
        let thresholds: [(Double,NSColor)] = [(0,.systemRed),(4.99,.systemRed),(5,.systemOrange),
            (19.99,.systemOrange),(20,.systemGreen),(100,.systemGreen)]
        for (remaining,color) in thresholds {
            precondition(MenuQuotaBar.color(for:remaining) == color)
        }
        let status = NSMenu()
        status.addItem(.separator())
        status.addItem(withTitle:"打开主界面", action:nil, keyEquivalent:"")
        for opening in 1...2 {
            if opening == 2 {
                menu.delayQuota = true
                menu.remaining = 77
            }
            panel.menuWillOpen(status)
            precondition(status.items.count == 4 && status.items[2].isSeparatorItem)
            let entries = status.items.compactMap { $0.view }.flatMap(views)
            let text = entries.compactMap { ($0 as? NSTextField)?.stringValue }
            precondition(text.contains("● 当前"))
            precondition(text.contains("name@example.test · plus"))
            precondition(!text.contains { $0.contains("abcdef") || $0.contains("bcdefg") })
            precondition(text.filter { $0.hasSuffix("%") } == ["82%","46%","12%","46%"])
            let resets = entries.compactMap { $0 as? NSTextField }.filter { $0.stringValue.hasSuffix("后重置") }
            precondition(resets.map { $0.stringValue } == ["1时30分后重置","3天16时后重置","1时30分后重置","3天16时后重置"])
            precondition(resets.allSatisfy { $0.toolTip != nil && $0.intrinsicContentSize.width <= $0.frame.width })
            let meters = entries.compactMap { $0 as? NSProgressIndicator }
            precondition(meters.allSatisfy { $0 is MenuQuotaBar })
            precondition(meters.map { $0.doubleValue } == [82,46,12,46])
            for (meter,reset) in zip(meters,resets) {
                precondition(meter.superview === reset.superview && reset.frame.maxY <= meter.frame.minY)
            }
            for item in status.items.compactMap({ $0.view }) {
                precondition(item.frame.width < 300 && item.frame.height > 52)
                let action = item.subviews.first { $0 is NSButton || ($0 as? NSTextField)?.stringValue == "● 当前" }!
                for meter in views(item).compactMap({ $0 as? NSProgressIndicator }) {
                    let rect = meter.convert(meter.bounds,to:item)
                    precondition(rect.midY == action.frame.midY && rect.maxX < action.frame.minX)
                }
            }
            let switches = entries.compactMap { $0 as? NSButton }
            precondition(switches.count == 1 && switches[0].title == "切换" && switches[0].isEnabled)
            precondition(menu.reads.count == opening * 2)
            if opening == 2 {
                // The cached meters stay visible until the second batch returns.
                menu.pendingQuota?()
                menu.pendingQuota = nil
                menu.delayQuota = false
                precondition(meters.map { $0.doubleValue } == [77,46,12,46])
                precondition(entries.compactMap { ($0 as? NSTextField)?.stringValue }.contains("77%"))
            }
            panel.menuDidClose(status)
        }
        window.orderBack(nil)
        panel.refresh()
        func click(_ title:String){
            let button=views(panel).compactMap{$0 as? NSButton}.first{$0.title==title || $0.accessibilityLabel()==title}
            precondition(button != nil,title)
            button!.performClick(nil)
            panel.layoutSubtreeIfNeeded()
        }
        func wakeButtons() -> [NSButton] {
            views(panel).compactMap { $0 as? NSButton }.filter { $0.title.contains("唤醒") }
        }
        func checkHover(_ control:NSControl) {
            let overlay = control.subviews.first{$0.identifier?.rawValue == "buttonHover"}!
            precondition(overlay.frame == control.bounds && overlay.bounds.width > 0)
            precondition(overlay.hitTest(.zero) == nil)
            let center = NSPoint(x:overlay.bounds.midX,y:overlay.bounds.midY)
            let event = NSEvent.mouseEvent(with:.mouseMoved,location:overlay.convert(center,to:nil),
                modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,
                eventNumber:0,clickCount:0,pressure:0)!
            func pixels() -> Data {
                let rep = overlay.bitmapImageRepForCachingDisplay(in:overlay.bounds)!
                overlay.cacheDisplay(in:overlay.bounds,to:rep)
                return rep.representation(using:.png,properties:[:])!
            }
            let normal = pixels()
            overlay.mouseEntered(with:event)
            precondition(pixels() != normal,"Missing hover color")
            control.isEnabled = false
            precondition(pixels() == normal,"Disabled control has hover color")
            control.isEnabled = true
            overlay.mouseExited(with:event)
            precondition(pixels() == normal,"Hover didn't clear")
        }
        checkHover(views(panel).compactMap{$0 as? NSButton}.first{$0.title=="前往局域网设置"}!)
        click("前往局域网设置")
        click("▸ 高级设置")
        click("启用局域网访问")
        click("生成配对码")
        precondition(views(panel).compactMap { $0 as? NSButton }.filter { $0.title.contains("生成") }.map { $0.title } == ["生成配对码"])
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
                if (1...4).contains(i) {
                    let glyphs = views(panel).compactMap { $0 as? NSImageView }.filter { $0.identifier?.rawValue == "contentSymbol" }
                    precondition(glyphs.count == 1)
                    let glyph = glyphs[0]
                    precondition(glyph.image?.isValid == true && glyph.symbolConfiguration != nil)
                    precondition(glyph.alignmentRect(forFrame:glyph.frame).size == NSSize(width:26,height:26))
                    precondition(glyph.contentTintColor == symbols[0].contentTintColor)
                    precondition((glyph.layer?.backgroundColor?.alpha ?? 0) == 0)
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
                    func checkButtons(_ titles:[String]) {
                        for title in titles {
                            let button = views(panel).compactMap{$0 as? NSButton}.first{$0.title==title}!
                            let rect = button.convert(button.bounds,to:scroll.documentView)
                            precondition(rect.minX >= 0 && rect.maxX <= scroll.contentSize.width && rect.width > 0, title)
                        }
                    }
                    func tab(_ index:Int) {
                        let control = views(panel).compactMap{$0 as? NSSegmentedControl}.first!
                        control.selectedSegment = index
                        control.sendAction(control.action,to:control.target)
                        panel.layoutSubtreeIfNeeded()
                    }
                    checkHover(views(panel).compactMap{$0 as? NSSegmentedControl}.first!)
                    checkButtons(["添加账号…","刷新额度","切换","移除"])
                    let labels = views(panel).compactMap{$0 as? NSTextField}
                    precondition(labels.filter{$0.stringValue=="● 已登录"}.count == 1)
                    let quotaLabels = labels.filter{$0.stringValue.hasSuffix("后重置") || $0.stringValue.hasSuffix("额度")}
                    precondition(quotaLabels.count == 8)
                    precondition(quotaLabels.allSatisfy{$0.frame.width >= $0.intrinsicContentSize.width})
                    let wake = wakeButtons()
                    precondition(wake.count == 2)
                    for button in wake {
                        let rect = button.convert(button.bounds,to:scroll.documentView)
                        precondition(button.title == "立即唤醒" && button.isEnabled)
                        precondition(rect.minX >= 0 && rect.maxX <= scroll.contentSize.width && rect.width >= button.intrinsicContentSize.width)
                    }
                    let bars = views(panel).compactMap{$0 as? NSProgressIndicator}
                    precondition(bars.map{$0.doubleValue} == [77,46,12,46])
                    precondition(bars.allSatisfy{$0.frame.width > 60})
                    let index = size.width == 690 ? 1 : 0
                    wake[index].performClick(nil)
                    precondition(menu.wakes.last == menu.accounts[index]["id"] as? String)
                    precondition(wakeButtons()[index].title == "正在唤醒…")
                    precondition(wakeButtons().allSatisfy { !$0.isEnabled })
                    menu.accountState = [:]
                    panel.refresh()
                    tab(1)
                    checkButtons(["添加唤醒任务…","立即唤醒…","编辑…","删除","暂停","恢复"])
                    let text = views(panel).compactMap{($0 as? NSTextField)?.stringValue}
                    precondition(text.contains("早间唤醒") && text.contains("夜间唤醒"))
                    precondition(text.filter{$0 == "name@example.test · plus · abcdef"}.count == 2)
                    precondition(text.contains("唤醒成功") && text.contains("唤醒失败"))
                    precondition(views(panel).compactMap{$0 as? NSButton}.filter{$0.title=="编辑…"}.count == 2)
                    precondition(views(panel).compactMap{$0 as? NSProgressIndicator}.isEmpty)
                    tab(0)
                }
            }
        }
        precondition(menu.reads == ["mock","other","mock","other"])
        precondition(menu.wakes == ["other","mock"] && menu.switches.isEmpty && menu.restarts == 0)
        precondition(Settings.resetText(5400) == "1 小时 30 分后重置")
        precondition(Settings.resetText(90000) == "1 天 1 小时后重置")
        precondition(Settings.resetText(0) == "已到重置时间")
        for immediate in [true,false] {
            let picker = WakePicker(menu.accounts,immediate:immediate)
            let boxes = views(picker).compactMap{$0 as? NSButton}
            precondition(picker.ids.isEmpty)
            boxes.first{$0.title == "全选"}!.performClick(nil)
            precondition(picker.ids == ["mock","other"])
            boxes.first{$0.title.contains("name@example.test")}!.performClick(nil)
            precondition(picker.ids == ["other"])
            precondition((picker.editor == nil) == immediate)
            if let editor = picker.editor { precondition((editor.value() as! Object)["kind"] as? String == "daily") }
        }
        let editing = WakePicker(menu.accounts,immediate:false,task:menu.tasks[0])
        precondition(editing.name.stringValue == "早间唤醒")
        precondition(editing.ids == ["mock","other"])
        precondition((editing.editor?.value() as? Object)?["hours"] as? Int == 5)
        for schedule:Object in [["kind":"daily","time":"08:30"],["kind":"weekly","time":"23:59","day":0],["kind":"interval","hours":5]] {
            let editor = WakeEditor(schedule)
            precondition(NSDictionary(dictionary:schedule).isEqual(to:editor.value() as! Object))
        }
        precondition(WakeEditor([:]).value() is NSNull)
        click("远程连接")
        click("停止服务")
        precondition(menu.routes==["pairing","pairing","revoke","web-tls","stop"])
        menu.failQuota = true
        panel.menuWillOpen(status)
        let cached = views(status.items[0].view!).compactMap { ($0 as? NSTextField)?.stringValue }
        precondition(cached.contains("77%") && cached.contains("刷新失败 · 缓存"))
        panel.menuDidClose(status)
        menu.failQuota = false
        // A weekly-only reply replaces two cached windows while the menu is open.
        menu.quotaOverrides["other"] = ["weekly":["remainingPercent":46.0,"resetsAt":Date().timeIntervalSince1970 + 320000]]
        menu.delayQuota = true
        panel.menuWillOpen(status)
        let pro = status.items[1].view!
        let switchButton = pro.subviews.compactMap { $0 as? NSButton }.first!
        let buttonFrame = switchButton.frame
        func bars(_ view:NSView) -> [NSProgressIndicator] { views(view).compactMap { $0 as? NSProgressIndicator } }
        func texts(_ view:NSView) -> [String] { views(view).compactMap { ($0 as? NSTextField)?.stringValue } }
        precondition(bars(pro).count == 2)
        menu.pendingQuota?()
        menu.pendingQuota = nil
        menu.delayQuota = false
        precondition(pro === status.items[1].view && switchButton.frame == buttonFrame)
        precondition(bars(pro).map { $0.doubleValue } == [46])
        let weekly = bars(pro)[0]
        let frame = weekly.convert(weekly.bounds,to:pro)
        precondition(frame.minX == 14 && frame.width == 174 && frame.maxX < buttonFrame.minX)
        precondition(texts(pro).contains("周额度") && texts(pro).contains("46%"))
        precondition(texts(pro).contains("3天16时后重置") && !texts(pro).contains("5 小时"))
        precondition(bars(status.items[0].view!).count == 2)
        panel.menuDidClose(status)
        panel.go(5)
        for size in [NSSize(width:690,height:490),NSSize(width:890,height:604)] {
            panel.frame.size = size
            panel.layoutSubtreeIfNeeded()
            precondition(bars(panel).map { $0.doubleValue } == [77,46,46])
            precondition(bars(panel).allSatisfy { $0.frame.width > 60 })
            precondition(texts(panel).filter { $0 == "5 小时额度" }.count == 1)
            precondition(texts(panel).filter { $0 == "周额度" }.count == 2)
            precondition(!texts(panel).contains("暂无额度数据"))
        }
        menu.failQuota = true
        panel.menuWillOpen(status)
        precondition(bars(status.items[1].view!).count == 1)
        precondition(texts(status.items[1].view!).contains("刷新失败 · 缓存"))
        panel.menuDidClose(status)
        menu.failQuota = false
        menu.quotaOverrides = ["mock":["fiveHour":["remainingPercent":0.0]],"other":[:]]
        panel.menuWillOpen(status)
        precondition(texts(status.items[0].view!).contains("0%"))
        precondition(texts(status.items[0].view!).contains("5 小时额度"))
        precondition(bars(status.items[1].view!).isEmpty && texts(status.items[1].view!).contains("暂无额度数据"))
        precondition(bars(panel).map { $0.doubleValue } == [0] && texts(panel).contains("剩余 0%"))
        precondition(texts(panel).filter { $0 == "暂无额度数据" }.count == 1)
        panel.menuDidClose(status)
        menu.quotaOverrides.removeAll()
        for state:Object in [["loggingIn":true],["queued":["other"]],["warning":"无法读取默认登录"]] {
            menu.accountState = state
            panel.menuWillOpen(status)
            let button = status.items[1].view!.subviews.compactMap { $0 as? NSButton }.first!
            precondition(!button.isEnabled)
            panel.menuDidClose(status)
            panel.go(5)
            if state["warning"] == nil { precondition(wakeButtons().allSatisfy { !$0.isEnabled }) }
            if state["queued"] != nil { precondition(wakeButtons()[1].title == "等待唤醒") }
        }
        var missing = menu.accounts
        missing[1]["needsLogin"] = true
        menu.accountState = ["rows":missing]
        panel.menuWillOpen(status)
        let missingItem = status.items[1].view!
        precondition(missingItem.subviews.compactMap { $0 as? NSButton }.first?.title == "重新登录…")
        panel.menuDidClose(status)
        panel.go(5)
        precondition(views(panel).compactMap { $0 as? NSButton }.contains { $0.title == "重新登录…" })
        precondition(wakeButtons().count == 1)
        menu.accountState = [:]
        panel.menuWillOpen(status)
        let quickSwitch = status.items[1].view!.subviews.compactMap { $0 as? NSButton }.first!
        precondition(quickSwitch.title == "切换" && menu.restarts == 0)
        quickSwitch.performClick(nil)
        panel.menuDidClose(status)
        RunLoop.main.run(until:Date().addingTimeInterval(0.1))
        precondition(menu.switches == ["other"] && menu.restarts == 1)
        click("切换")
        precondition(window.attachedSheet == nil)
        precondition(menu.switches == ["other","mock"] && menu.restarts == 2)
        print("AppKit settings smoke passed")
    }
}
