import AppKit
import ApplicationServices

// The bridge only addresses the focused Codex window. It never posts global
// keystrokes, activates a window, uses the clipboard or clicks coordinates.
struct Request: Decodable {
    let title: String
    let anchors: [String]
    let message: String?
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
func handle(_ request: Request) -> [String:Any] {
    guard AXIsProcessTrusted() else {return ["state":"permission"]}
    let apps=NSRunningApplication.runningApplications(withBundleIdentifier:"com.openai.codex")
    let away=["state":"away"]
    guard apps.count==1,let app=apps.first,!app.isHidden,!request.title.isEmpty else {return away}
    let root=AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root,0.25)
    guard let window=focused(root),attr(window,"AXMinimized") as? Bool != true else{return away}
    let mismatch=["state":"mismatch"]
    var page:AXUIElement?, transcript:AXUIElement?, bodies=[AXUIElement]()
    var remaining=3000
    func locate(_ n:AXUIElement,_ depth:Int,_ inside:Bool) {
        remaining-=1
        guard remaining>0,depth<60 else{return}
        let r=role(n)
        if r=="AXWebArea" {
            guard !inside,str(n,"AXTitle")==request.title else{return}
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
    locate(window,0,false)
    guard let page else{return away}
    guard remaining>0,bodies.count==1,let transcript else{return mismatch}
    let body=bodies[0]
    let editors=kids(body).filter{role($0)=="AXTextArea" && classes($0).contains("ProseMirror")}
    guard editors.count==1 else{return mismatch}
    let editor=editors[0]
    func same()->Bool {
        guard let current=focused(root),CFEqual(current,window),str(page,"AXTitle")==request.title,
              kids(body).contains(where:{CFEqual($0,editor)}),let owner=attr(editor,"AXWindow"),CFEqual(owner,window) else{return false}
        return true
    }
    func empty()->Bool {
        guard let v=attr(editor,"AXValue") as? String, v.isEmpty || v=="\n" else{return false}
        return kids(editor).isEmpty || kids(editor).contains{classes($0).contains("placeholder")}
    }
    func buttons()->[AXUIElement] {kids(body).filter{role($0)=="AXButton"}}
    func busy()->Bool { buttons().contains {["停止","停止生成","停止任务","Stop","Stop generating","Stop task"].contains(name($0))} }
    func texts(_ n:AXUIElement,_ depth:Int=0)->[String] {
        if depth>8{return []}
        if role(n)=="AXStaticText"{return [str(n,"AXValue")]}
        return kids(n).flatMap{texts($0,depth+1)}
    }
    // Only return the public text of the most recent reply. Do not read
    // collapsed tool details, reasoning, sidebar chats or the local draft.
    var users=[String](),reply=[String]()
    func collect(_ n:AXUIElement,_ depth:Int) {
        guard depth<5,role(n)=="AXGroup" else{return}
        let c=classes(n)
        if c.contains("bg-user-message"){
            users.append(norm(texts(n).joined(separator:" ")))
            reply=[]
        }else if c.contains("markdown-prose-text") && c.contains(where:{$0.hasPrefix("Paragraph-")}) {
            reply.append(texts(n).joined())
        }else if depth<2 && !c.contains("outline-none") {
            for child in kids(n).suffix(60){collect(child,depth+1)}
        }
    }
    for item in kids(transcript).suffix(4){collect(item,0)}
    let anchors=Set(request.anchors.map(norm).filter{!$0.isEmpty})
    guard let latest=users.last, anchors.contains(latest),same() else{return mismatch}
    let model=kids(body).first{role($0)=="AXPopUpButton" && name($0).lowercased().hasPrefix("gpt-")}
    guard let message=request.message else{
        return ["state":"connected","busy":busy(),"draft":!empty(),"model":model.map(name) ?? "",
                "user":String(latest.prefix(16000)), "reply":String(reply.joined(separator:"\n\n").prefix(32000))]
    }
    guard !message.isEmpty,message.utf16.count<=32000,request.anchors.first.map(norm)==latest,
          same(),empty(),!busy(),!buttons().contains(where:{["发送","Send","排队","Queue"].contains(name($0))}) else{return ["state":"occupied"]}
    guard AXUIElementSetAttributeValue(editor,"AXValue" as CFString,message as CFString) == .success else{return ["state":"editFailed"]}
    for _ in 0..<20 {
        usleep(60000)
        guard same() else{return ["state":"changed"]}
        guard let value=attr(editor,"AXValue") as? String, value==message || value==message+"\n" else{continue}
        let send=buttons().filter{["发送","Send"].contains(name($0)) && attr($0,"AXEnabled") as? Bool==true}
        guard send.count==1,!busy() else{continue}
        guard same(),str(editor,"AXValue")==value else{return ["state":"changed"]}
        // Exactly one press, even if the UI cannot acknowledge it.
        guard AXUIElementPerformAction(send[0],kAXPressAction as CFString) == .success else{return ["state":"unknown"]}
        for _ in 0..<35 {
            usleep(80000)
            guard same() else{break}
            if empty() {return ["state":"sent"]}
        }
        return ["state":"unknown"]
    }
    return ["state":"editFailed"]
}
while let line=readLine() {
    autoreleasepool{
        let request=try? JSONDecoder().decode(Request.self,from:Data(line.utf8))
        let result=request.map(handle) ?? ["state":"invalid"]
        let data=try! JSONSerialization.data(withJSONObject:result)
        print(String(decoding:data,as:UTF8.self))
    }
    fflush(stdout)
}
