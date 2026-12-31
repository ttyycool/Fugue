import AppKit
import ApplicationServices
import ScreenCaptureKit
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
struct Failure: Error { let reason: String }
func v(_ e: AXUIElement, _ name: String) -> CFTypeRef? { var result: CFTypeRef?; return AXUIElementCopyAttributeValue(e,name as CFString,&result) == .success ? result:nil }
func t(_ e: AXUIElement, _ name: String) -> String { v(e,name) as? String ?? "" }
func frame(_ e: AXUIElement) -> CGRect? {
    guard let p=v(e,kAXPositionAttribute),let z=v(e,kAXSizeAttribute),CFGetTypeID(p)==AXValueGetTypeID(),CFGetTypeID(z)==AXValueGetTypeID()else{return nil}
    var a=CGPoint.zero,b=CGSize.zero;guard AXValueGetValue(unsafeBitCast(p,to:AXValue.self),.cgPoint,&a),AXValueGetValue(unsafeBitCast(z,to:AXValue.self),.cgSize,&b)else{return nil};return CGRect(origin:a,size:b)
}
func nodes(_ e: AXUIElement) -> [AXUIElement] {
    var result:[AXUIElement]=[]
    func visit(_ e:AXUIElement,_ depth:Int){guard depth<24,result.count<5000 else{return};result.append(e)
        guard t(e,kAXRoleAttribute) != "AXBrowser" && t(e,kAXRoleAttribute) != "AXTable" else{return}
        for attr in [kAXChildrenAttribute,"AXSheets"]{(v(e,attr)as?[AXUIElement] ?? []).forEach{visit($0,depth+1)}}
    };visit(e,0);return result
}
func run() throws {
    guard CommandLine.arguments.count==4,let pid=Int32(CommandLine.arguments[1]),let app=NSRunningApplication(processIdentifier:pid),app.bundleIdentifier=="local.fugue.debug",
          app.bundleURL?.resolvingSymlinksInPath().path==FileManager.default.currentDirectoryPath+"/.cache/debug/FugueDebug.app",AXIsProcessTrusted()else{throw Failure(reason:"Explicit owned debug app required")}
    let output=URL(fileURLWithPath:CommandLine.arguments[2]),mode=CommandLine.arguments[3],ax=AXUIElementCreateApplication(pid);AXUIElementSetMessagingTimeout(ax,1)
    var phase="initial",report:[String:Any]=["pid":pid,"mode":mode]
    func admitted()throws{let s=CGSessionCopyCurrentDictionary()as?[String:Any];guard s != nil,s?["CGSSessionScreenIsLocked"]as?Bool != true,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else{throw Failure(reason:"Owned editor foreground lost at "+phase)}}
    func windows()->[AXUIElement]{v(ax,kAXWindowsAttribute)as?[AXUIElement] ?? []}
    func all()->[AXUIElement]{windows().flatMap(nodes)}
    func find(_ id:String)->AXUIElement?{all().first{t($0,kAXIdentifierAttribute)==id}}
    func wait(_ condition:()->Bool)throws{let end=Date().addingTimeInterval(4);while !condition(){try admitted();if Date()>end{throw Failure(reason:"Deadline at "+phase)};RunLoop.current.run(until:Date().addingTimeInterval(0.02))}}
    func key(_ code:CGKeyCode,_ flags:CGEventFlags=[])throws{for down in [true,false]{try admitted();let e=CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:down)!;e.flags=flags;e.post(tap:.cgSessionEventTap)};RunLoop.current.run(until:Date().addingTimeInterval(0.08))}
    func panel()->AXUIElement?{all().first{t($0,kAXRoleAttribute)==kAXSheetRole} ?? windows().first{t($0,kAXIdentifierAttribute)=="fugue-settings-window"}}
    func hit(_ point:CGPoint)throws{try admitted();var hit:AXUIElement?,owner:Int32=0;guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x),Float(point.y),&hit) == .success,let hit else{throw Failure(reason:"Editor hit unavailable")};AXUIElementGetPid(hit,&owner);guard owner==pid else{throw Failure(reason:"Editor hit is not owned")}}
    func reveal(_ id:String)throws->AXUIElement{
        phase=id
        for _ in 0..<18{
            if let e=find(id){_ = AXUIElementPerformAction(e,"AXScrollToVisible"as CFString);RunLoop.current.run(until:Date().addingTimeInterval(0.05))
                let fixed = ["fugue-theme-editor-name","fugue-theme-editor-save","fugue-theme-editor-cancel","fugue-theme-editor-revert"].contains(id)
                let top:CGFloat = fixed ? 8:80, bottom:CGFloat = fixed ? 8:70
                if let r=frame(e),let p=panel(),let box=frame(p),r.midY>box.minY+top,r.midY<box.maxY-bottom{return e}}
            guard let p=panel(),let box=frame(p)else{throw Failure(reason:"Owned panel unavailable")}
            let point=CGPoint(x:box.maxX-38,y:box.midY);try hit(point)
            let r=find(id).flatMap(frame),direction:Int32=r.map{$0.midY<box.midY ? 150:-150} ?? -150
            let wheel=CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:1,wheel1:direction,wheel2:0,wheel3:0)!;wheel.location=point;wheel.post(tap:.cgSessionEventTap);RunLoop.current.run(until:Date().addingTimeInterval(0.08))
        }
        throw Failure(reason:"Editor control is not visible: "+id)
    }
    func click(_ id:String)throws{
        let e=try reveal(id);guard let box=frame(e)else{throw Failure(reason:"Editor control frame missing")}
        let point=CGPoint(x:box.midX,y:box.midY);try hit(point)
        for type in [CGEventType.mouseMoved,.leftMouseDown,.leftMouseUp]{try admitted();let event=CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:.left)!;event.flags=[];event.setIntegerValueField(.mouseEventClickState,value:1);event.post(tap:.cgSessionEventTap)}
        RunLoop.current.run(until:Date().addingTimeInterval(0.12))
    }
    func enter(_ id:String,_ text:String)throws{
        let e=try reveal(id);try click(id)
        try wait{guard let focused=v(ax,kAXFocusedUIElementAttribute)else{return false};let f=unsafeBitCast(focused,to:AXUIElement.self);return CFEqual(f,e) || t(f,kAXIdentifierAttribute)==id}
        try key(0,[.maskCommand])
        for c in text.utf16{for down in [true,false]{try admitted();let event=CGEvent(keyboardEventSource:nil,virtualKey:0,keyDown:down)!;event.flags=[];event.keyboardSetUnicodeString(stringLength:1,unicodeString:[c]);event.post(tap:.cgSessionEventTap)};RunLoop.current.run(until:Date().addingTimeInterval(0.015))}
        try wait{t(e,kAXValueAttribute)==text};try key(48)
    }

    if mode == "glass" || mode == "classic" {
        let group=try reveal("fugue-interface-style")
        let children=nodes(group)
        report["segments"]=children.map{["id":t($0,kAXIdentifierAttribute),"role":t($0,kAXRoleAttribute),"title":t($0,kAXTitleAttribute),"description":t($0,kAXDescriptionAttribute),"value":t($0,kAXValueAttribute)]}
        try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output)
        let label=mode.capitalized
        guard let target=children.first(where:{[t($0,kAXTitleAttribute),t($0,kAXDescriptionAttribute)].contains(label)}),let box=frame(target) else{throw Failure(reason:"Style segment missing: "+label)}
        let point=CGPoint(x:box.midX,y:box.midY);try hit(point)
        for type in [CGEventType.mouseMoved,.leftMouseDown,.leftMouseUp]{try admitted();let event=CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:.left)!;event.post(tap:.cgSessionEventTap)}
        RunLoop.current.run(until:Date().addingTimeInterval(0.15))
    } else if mode == "panes" {try click("fugue-interface-pane-glass")}
    else if mode == "tint" {try click("fugue-interface-tint")}
    else if mode != "capture" {throw Failure(reason:"Unknown mode")}
    if mode != "capture" {
        guard let settings=(v(ax,kAXWindowsAttribute)as?[AXUIElement] ?? []).first(where:{t($0,kAXIdentifierAttribute)=="fugue-settings-window"}),let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        RunLoop.current.run(until:Date().addingTimeInterval(0.2))
    }
    if #available(macOS 15.0,*), mode == "capture" {
        var content:SCShareableContent?,error:Error?,done=false
        SCShareableContent.getExcludingDesktopWindows(false,onScreenWindowsOnly:true){c,e in content=c;error=e;done=true};try wait{done};if let error{throw error}
        guard let window=content?.windows.first(where:{$0.owningApplication?.processID==pid && $0.frame.width>700 && $0.frame.height>400})else{throw Failure(reason:"Owned terminal capture missing")}
        let config=SCStreamConfiguration();config.width=Int(window.frame.width*2);config.height=Int(window.frame.height*2);config.showsCursor=false;config.ignoreShadowsSingleWindow=true;config.colorSpaceName=CGColorSpace.sRGB
        var shot:CGImage?;done=false;SCScreenshotManager.captureImage(contentFilter:SCContentFilter(desktopIndependentWindow:window),configuration:config){i,e in shot=i;error=e;done=true};try wait{done};if let error{throw error}
        guard let shot,let png=NSBitmapImageRep(cgImage:shot).representation(using:.png,properties:[:])else{throw Failure(reason:"Screenshot empty")}
        let file=output.deletingPathExtension().appendingPathExtension("png");try png.write(to:file);report["screenshot"]=file.path
    }
    report["passed"]=true;try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output);print(output.path)
}
do{try run()}catch{print(error);exit(1)}
