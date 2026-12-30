import AppKit
import ApplicationServices

// Auto-continue can also target a uniquely verified background window. It never posts
// global keystrokes, activates a window, uses the clipboard or clicks coordinates.
struct Request: Decodable {
    let title: String
    let anchors: [String]
    var message: String?
    let autoThreadId: String?
    let previous: Snapshot?
    let followUp: Bool?
    let interrupt: Bool?
    let checkOpen: Bool?
}
struct Snapshot: Decodable {
    let minimized: Bool?
    let busy: Bool
    let draft: Bool
    let reply: String
    let activity: String?
    func matches(_ value: [String:Any]) -> Bool {
        value["state"] as? String == "connected" &&
        value["minimized"] as? Bool == minimized &&
        value["busy"] as? Bool == busy && value["draft"] as? Bool == draft &&
        value["reply"] as? String == reply && value["activity"] as? String == activity
    }
}
func attr(_ n: AXUIElement, _ key: String) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(n,key as CFString,&value) == .success else { return nil }
    return value
}
func str(_ n: AXUIElement, _ key: String) -> String { attr(n,key) as? String ?? "" }
func role(_ n: AXUIElement) -> String { str(n,"AXRole") }
func kids(_ n: AXUIElement) -> [AXUIElement] { attr(n,"AXChildren") as? [AXUIElement] ?? [] }
func classes(_ n: AXUIElement) -> [String] { attr(n,"AXDOMClassList") as? [String] ?? [] }
func name(_ n: AXUIElement) -> String {
    let title = str(n,"AXTitle")
    return title.isEmpty ? str(n,"AXDescription") : title
}
func norm(_ s: String) -> String { s.split(whereSeparator: { $0.isWhitespace }).joined(separator:" ") }
func focused(_ root: AXUIElement) -> AXUIElement? {
    guard let w=attr(root,"AXFocusedWindow"), CFGetTypeID(w)==AXUIElementGetTypeID() else { return nil }
    return (w as! AXUIElement)
}
// A subscription only lives for one authenticated long poll. Watch structure,
// never the text of an editor. Some macOS builds coalesce accessibility events.
final class Observer {
    private var observer: AXObserver?
    private var registrations = [(AXUIElement, CFString)]()
    private(set) var changed = false
    func attach(_ pid: pid_t, _ root: AXUIElement, _ page: AXUIElement, _ transcript: AXUIElement, _ body: AXUIElement) {
        guard observer == nil else { return }
        var ref: AXObserver?
        guard AXObserverCreate(pid, { _,_,_,raw in
            if let raw { Unmanaged<Observer>.fromOpaque(raw).takeUnretainedValue().changed = true }
        }, &ref) == .success, let ref else { return }
        observer = ref
        let context=Unmanaged.passUnretained(self).toOpaque()
        for (element, events) in [(root, ["AXFocusedWindowChanged","AXApplicationHidden"]),
                                  (page, ["AXTitleChanged","AXLayoutChanged"]),
                                  (transcript, ["AXLayoutChanged","AXValueChanged","AXUIElementDestroyed"]),
                                  (body, ["AXLayoutChanged","AXUIElementDestroyed"])] {
            for event in events where AXObserverAddNotification(ref, element, event as CFString, context) == .success {
                registrations.append((element,event as CFString))
            }
        }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(ref), .defaultMode)
    }
    func wait(until deadline: TimeInterval) {
        changed = false
        let start = ProcessInfo.processInfo.systemUptime
        // Bound bursts to ten reads per second even while the transcript streams.
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            let until = min(deadline, start + (changed ? 0.10 : 0.32))
            if now >= until { return }
            if changed {
                Thread.sleep(forTimeInterval: until - now)
                return
            }
            if CFRunLoopRunInMode(.defaultMode, until - now, true) == .finished {
                Thread.sleep(forTimeInterval: until - now)
                return
            }
        }
    }
    deinit {
        guard let observer else {return}
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        for (element,event) in registrations { AXObserverRemoveNotification(observer,element,event) }
    }
}
func handle(_ request: Request, observer: Observer? = nil) -> [String:Any] {
    guard AXIsProcessTrusted() else {return ["state":"permission"]}
    let apps=NSRunningApplication.runningApplications(withBundleIdentifier:"com.openai.codex")
    let away=["state":"away"]
    let target=request.autoThreadId.flatMap(UUID.init(uuidString:))
    guard apps.count==1,let app=apps.first,!app.isHidden,target != nil || !request.title.isEmpty else {return away}
    let root=AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root,0.25)
    // macOS clears AXFocusedWindow when the last window is minimized.
    // Resolve only the matching web area, never raise or unminimize a candidate.
    let active=focused(root)
    let windows=attr(root,"AXWindows") as? [AXUIElement] ?? []
    var candidates=windows.filter { target != nil || attr($0,"AXMinimized") as? Bool == true }
    if let active, !candidates.contains(where:{CFEqual($0,active)}) { candidates.append(active) }
    guard !candidates.isEmpty, target != nil || candidates.count<=12 else{return away}
    let mismatch=["state":"mismatch"]
    var page:AXUIElement?, transcript:AXUIElement?, bodies=[AXUIElement]()
    var remaining=3000
    func locate(_ n:AXUIElement,_ depth:Int,_ inside:Bool) {
        remaining-=1
        guard remaining>0,depth<60 else{return}
        let r=role(n)
        if r=="AXWebArea" {
            guard !inside else{return}
            if let target, let actual=localThread(n) {
                guard actual==target else{return}
            } else {
                guard !request.title.isEmpty,str(n,"AXTitle")==request.title else{return}
            }
            if page != nil {remaining=0;return}
            page=n
        } else if r=="AXGroup" && inside {
            let c=classes(n)
            if c.contains("electron:transcript-description-color"){ transcript=n;return }
            if c.contains(where:{$0.hasPrefix("ComposerLayoutBody-")}) {bodies.append(n);return}
            if c.contains(where:{$0.hasPrefix("sidebar-")}) {return}
        } else if !["AXWindow","AXGroup","AXScrollArea","AXSplitGroup"].contains(r){return}
        for child in kids(n){locate(child,depth+1,inside || r=="AXWebArea")}
    }
    for candidate in candidates { locate(candidate,0,false) }
    guard remaining>0 else{return mismatch}
    guard let page,let owner=attr(page,"AXWindow"),
          let window=candidates.first(where:{CFEqual(owner,$0)}),
          let minimized=attr(window,"AXMinimized") as? Bool else{return away}
    if request.checkOpen == true {return ["state":"open","minimized":minimized]}
    guard remaining>0,bodies.count==1,let transcript else{return mismatch}
    // Without a verifiable local URL we require the unique title and
    // user-message anchor supplied by the manager. Never downgrade a URL
    // match to a title match while the window is changing.
    let exact=target != nil && localThread(page)==target
    let body=bodies[0]
    let editors=kids(body).filter{role($0)=="AXTextArea" && classes($0).contains("ProseMirror")}
    guard editors.count==1 else{return mismatch}
    let editor=editors[0]
    func editing()->Bool {
        target != nil && app.isActive && focused(root).map{CFEqual($0,window)} == true &&
            attr(editor,"AXFocused") as? Bool == true && !idle()
    }
    func same()->Bool {
        if editing() {return false}
        if exact {
            guard localThread(page)==target else{return false}
        } else {
            if let target, let actual=localThread(page), actual != target {return false}
            guard str(page,"AXTitle")==request.title else{return false}
        }
        guard !app.isHidden, !app.isTerminated, attr(window,"AXMinimized") as? Bool == minimized,
              let pageWindow=attr(page,"AXWindow"),CFEqual(pageWindow,window),
              let transcriptWindow=attr(transcript,"AXWindow"),CFEqual(transcriptWindow,window),
              kids(body).contains(where:{CFEqual($0,editor)}),let owner=attr(editor,"AXWindow"),CFEqual(owner,window) else{return false}
        if minimized || target != nil {
            let current=attr(root,"AXWindows") as? [AXUIElement] ?? []
            return current.contains{CFEqual($0,window)}
        }
        return focused(root).map{CFEqual($0,window)} ?? false
    }
    func empty()->Bool {
        guard let v=attr(editor,"AXValue") as? String, v.isEmpty || v=="\n" else{return false}
        return kids(editor).isEmpty || kids(editor).contains{classes($0).contains("placeholder")}
    }
    func buttons()->[AXUIElement] {kids(body).filter{role($0)=="AXButton"}}
    func stops()->[AXUIElement] { buttons().filter {["停止","停止生成","停止任务","Stop","Stop generating","Stop task"].contains(name($0))} }
    func busy()->Bool { !stops().isEmpty }
    func texts(_ n:AXUIElement,_ depth:Int=0)->[String] {
        if depth>8{return []}
        if role(n)=="AXStaticText"{return [str(n,"AXValue")]}
        return kids(n).flatMap{texts($0,depth+1)}
    }
    // Only return the public text of the most recent reply. Do not read
    // collapsed tool details, reasoning, sidebar chats or the local draft.
    var users=[String](),reply=[String](),activity="",split=false
    func collect(_ n:AXUIElement,_ depth:Int) {
        guard depth<5,role(n)=="AXGroup" else{return}
        let c=classes(n)
        if c.contains("bg-user-message"){
            users.append(norm(texts(n).joined(separator:" ")))
            reply=[]; activity=""; split=false
        }else if c.contains("group/activity-header") {
            split=true
            let controls = kids(n).filter{role($0)=="AXButton" && classes($0).contains("inset-0")}
            if controls.count==1 {
                let label=name(controls[0]).trimmingCharacters(in:.whitespacesAndNewlines)
                if label.utf16.count<=160 && label.rangeOfCharacter(from:.controlCharacters)==nil {activity=label}
            }
        }else if c.contains("markdown-prose-text") && c.contains(where:{$0.hasPrefix("Paragraph-")}) {
            if split {reply=[];split=false;activity=""}
            reply.append(texts(n).joined())
        }else if depth<2 && !c.contains("outline-none") {
            for child in kids(n).suffix(60){collect(child,depth+1)}
        }
    }
    for item in kids(transcript).suffix(4){collect(item,0)}
    let anchors=Set(request.anchors.map(norm).filter{!$0.isEmpty})
    if editing() {return ["state":"userActive"]}
    let latest=users.last
    guard exact || latest.map(anchors.contains)==true, same() else{return mismatch}
    if request.interrupt == true {
        let controls=stops()
        guard request.message==nil,request.followUp != true,controls.count==1,
              attr(controls[0],"AXEnabled") as? Bool == true,same(),
              stops().contains(where:{CFEqual($0,controls[0])}) else{return ["state":"changed"]}
        guard AXUIElementPerformAction(controls[0],kAXPressAction as CFString) == .success else{return ["state":"unknown"]}
        return ["state":"interruptRequested"]
    }
    guard let message=request.message else{
        observer?.attach(app.processIdentifier,root,page,transcript,body)
        let working=busy()
        guard same(), !app.isHidden, let owner=attr(transcript,"AXWindow"), CFEqual(owner,window) else{return mismatch}
        return ["state":"connected","minimized":minimized,"busy":working,"draft":!empty(),
                "activity":working ? activity : "", "reply":String(reply.joined(separator:"\n\n").prefix(32000))]
    }
    let followUp = request.followUp == true
    // Follow-ups must use an explicit in-progress control. A generic Send or
    // Stop button is never a substitute if the turn ends during composition.
    func action(_ label:String) -> String? {
        if followUp {
            if ["Steer","Steer task","插话","引导","引导任务"].contains(label) {return "steered"}
            if ["Queue","Queue message","排队","排队发送","加入队列"].contains(label) {return "queued"}
        } else if ["发送","Send"].contains(label) { return "sent" }
        return nil
    }
    guard !message.isEmpty,message.utf16.count<=32000,exact || request.anchors.first.map(norm)==latest,
          same(),empty(),busy()==followUp,!buttons().contains(where:{action(name($0)) != nil}) else{return ["state":"occupied"]}
    guard AXUIElementSetAttributeValue(editor,"AXValue" as CFString,message as CFString) == .success else{return ["state":"editFailed"]}
    for _ in 0..<20 {
        usleep(60000)
        guard same() else{return ["state":"changed"]}
        guard let value=attr(editor,"AXValue") as? String, value==message || value==message+"\n" else{continue}
        let available=buttons().filter { action(name($0)) != nil && attr($0,"AXEnabled") as? Bool == true }
        guard busy()==followUp, !available.isEmpty else{continue}
        let preferred=available.filter{action(name($0))=="steered"}
        let send=preferred.isEmpty ? available : preferred
        guard send.count==1,let result=action(name(send[0])) else{continue}
        users.removeAll()
        for item in kids(transcript).suffix(4){collect(item,0)}
        guard users.last==latest,same(),busy()==followUp,action(name(send[0]))==result,
              str(editor,"AXValue")==value else{return ["state":"changed"]}
        // Exactly one press, even if the UI cannot acknowledge it.
        guard AXUIElementPerformAction(send[0],kAXPressAction as CFString) == .success else{return ["state":"unknown"]}
        for _ in 0..<35 {
            usleep(80000)
            guard same() else{break}
            if empty() {return ["state":result]}
        }
        return ["state":"unknown"]
    }
    if followUp,same(),let text=attr(editor,"AXValue") as? String,text==message || text==message+"\n" {
        return ["state":"draft"]
    }
    return ["state":"editFailed"]
}
func respond(_ request:Request) -> [String:Any] {
    // A wait request must never execute an edit, even if the window changes.
    guard let previous=request.previous else {return handle(request)}
    guard request.message==nil,request.interrupt != true,request.checkOpen != true else {return ["state":"invalid"]}
    let observer=Observer()
    let until=ProcessInfo.processInfo.systemUptime + 1.6
    while true {
        let frame=autoreleasepool {handle(request,observer:observer)}
        if !previous.matches(frame) || ProcessInfo.processInfo.systemUptime>=until {return frame}
        observer.wait(until:until)
    }
}
// Only the native auto-continue session can navigate. Require an exact
// local thread URL on a sidebar link, never a link in the conversation.
func localThread(_ node: AXUIElement) -> UUID? {
    guard let url = attr(node,"AXURL") as? URL, url.scheme == "app", url.host == "-",
          url.pathComponents.count == 3, url.pathComponents[1] == "local" else { return nil }
    return UUID(uuidString:url.lastPathComponent)
}

func idle() -> Bool {
    guard let any = CGEventType(rawValue: UInt32.max) else {return false}
    return CGEventSource.secondsSinceLastEventType(.combinedSessionState,eventType:any) >= 30
}

struct Sidebar {
    let current: UUID
    let links: [UUID:AXUIElement]
    static func read(_ window:AXUIElement) -> Sidebar? {
        var current: UUID?, links = [UUID:AXUIElement]()
        var budget = 2500
        func walk(_ node:AXUIElement, _ depth:Int, _ inSidebar:Bool) {
            budget -= 1
            guard budget > 0, depth < 55 else {return}
            let type = role(node)
            if type == "AXWebArea" {
                if current != nil {budget=0;return}
                current = localThread(node)
                guard current != nil else {return}
            }
            if type == "AXLink" {
                if inSidebar, let id=localThread(node) {
                    if links[id] != nil {budget=0;return}
                    links[id] = node
                }
                return
            }
            guard ["AXWindow","AXGroup","AXScrollArea","AXSplitGroup","AXWebArea","AXList","AXRow","AXOutline"].contains(type) else {return}
            let css = classes(node)
            guard !css.contains("electron:transcript-description-color"),
                  !css.contains(where:{$0.hasPrefix("ComposerLayoutBody-")}) else {return}
            let sidebar = inSidebar || css.contains(where:{$0.hasPrefix("sidebar-")})
            for child in kids(node) {walk(child,depth+1,sidebar)}
        }
        walk(window,0,false)
        guard budget > 0, let current else {return nil}
        return Sidebar(current:current,links:links)
    }
}

func output(_ result:[String:Any]) {
    let data=try! JSONSerialization.data(withJSONObject:result)
    print(String(decoding:data,as:UTF8.self))
    fflush(stdout)
}

// Stay in the same process from preview until the manager rechecks the
// queue, account, latest turn and opt-in. EOF means cancellation.
func autoContinue(_ request:Request) {
    guard let target = request.autoThreadId.flatMap(UUID.init(uuidString:)),
          request.previous == nil, request.message == nil, request.interrupt != true,
          request.followUp != true, request.checkOpen != true else {
        output(["state":"invalid"]);return
    }
    // Electron can expose only the window shell until an accessibility
    // client requests its web contents. Do not raise or focus the window.
    if AXIsProcessTrusted() {
        let apps=NSRunningApplication.runningApplications(withBundleIdentifier:"com.openai.codex")
        if apps.count==1,let app=apps.first,!app.isHidden {
            let root=AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root,0.25)
            if attr(root,"AXManualAccessibility") as? Bool != true,
               AXUIElementSetAttributeValue(root,"AXManualAccessibility" as CFString,kCFBooleanTrue) == .success {
                usleep(200000)
            }
        }
    }
    var frame = handle(request)
    var restore: (() -> Void)?
    defer {restore?()}
    if frame["state"] as? String == "away", AXIsProcessTrusted() {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier:"com.openai.codex")
        guard apps.count == 1, let app=apps.first, !app.isHidden else {output(frame);return}
        let root=AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.25)
        guard let window=focused(root), attr(window,"AXMinimized") as? Bool == false else {output(frame);return}
        func unchanged() -> Bool {
            idle() && !app.isTerminated && !app.isHidden && focused(root).map{CFEqual($0,window)} == true
        }
        guard idle() else {output(["state":"userActive"]);return}
        guard let sidebar=Sidebar.read(window), sidebar.current != target,
              sidebar.links[sidebar.current] != nil, let link=sidebar.links[target],
              localThread(link)==target, unchanged(),
              AXUIElementPerformAction(link,kAXPressAction as CFString) == .success else {output(frame);return}
        restore = {
            guard unchanged(), let after=Sidebar.read(window),after.current==target,
                  let back=after.links[sidebar.current],localThread(back)==sidebar.current,unchanged() else {return}
            _ = AXUIElementPerformAction(back,kAXPressAction as CFString)
        }
        let until=ProcessInfo.processInfo.systemUptime + 3
        repeat {
            usleep(180000)
            guard unchanged() else {output(["state":"userActive"]);return}
            frame=handle(request)
        } while frame["state"] as? String != "connected" && ProcessInfo.processInfo.systemUptime < until
    }
    guard frame["state"] as? String == "connected" else {output(frame);return}
    let draft=frame["draft"] as? Bool != false, busy=frame["busy"] as? Bool != false
    output(["state":"connected","draft":draft,"busy":busy])
    guard !draft, !busy, let line=readLine(),
          let command=try? JSONDecoder().decode([String:String].self,from:Data(line.utf8)),
          command == ["message":"continue"] else {return}
    guard restore == nil || idle() else {output(["state":"changed"]);return}
    var send = request
    send.message = "continue"
    output(handle(send))
}

let automatic = CommandLine.arguments.dropFirst().elementsEqual(["--auto-continue"])
while let line=readLine() {
    autoreleasepool{
        guard let request=try? JSONDecoder().decode(Request.self,from:Data(line.utf8)) else {
            output(["state":"invalid"]);return
        }
        if automatic {autoContinue(request)}
        else if request.autoThreadId == nil {output(respond(request))}
        else {output(["state":"invalid"])}
    }
    if automatic {break}
}
