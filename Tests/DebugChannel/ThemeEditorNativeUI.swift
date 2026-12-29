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
    defer {
        report["phase"]=phase
        report["frontmostPID"]=NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        report["ownedAppActive"]=app.isActive
        if report["passed"]==nil{report["passed"]=false}
        if report["passed"]as?Bool != true {
            report["fieldDiagnostics"]=(v(ax,kAXWindowsAttribute)as?[AXUIElement] ?? []).flatMap(nodes).filter{t($0,kAXIdentifierAttribute)==phase}.map{["role":t($0,kAXRoleAttribute),"value":t($0,kAXValueAttribute)]}
            if let focused=v(ax,kAXFocusedUIElementAttribute){let element=unsafeBitCast(focused,to:AXUIElement.self);report["focusedDiagnostic"]=["role":t(element,kAXRoleAttribute),"identifier":t(element,kAXIdentifierAttribute),"value":t(element,kAXValueAttribute)]}
        }
        try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output)
    }
    let originalPointer=CGEvent(source:nil)?.location;var lastPointer:CGPoint?
    defer {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier==pid,let originalPointer,let lastPointer,let current=CGEvent(source:nil)?.location,hypot(current.x-lastPointer.x,current.y-lastPointer.y)<2,![CGMouseButton.left,.right,.center].contains(where:{CGEventSource.buttonState(.combinedSessionState,button:$0)}) {
            CGEvent(mouseEventSource:nil,mouseType:.mouseMoved,mouseCursorPosition:originalPointer,mouseButton:.left)?.post(tap:.cgSessionEventTap)
        }
    }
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
        if find("fugue-theme-editor-name")==nil,
           id.hasPrefix("fugue-theme-new-") || id.hasPrefix("fugue-theme-light") || id.hasPrefix("fugue-theme-dark") || id=="fugue-theme-import" || id.hasPrefix("fugue-theme-edit-") {
            if let category=find("fugue-settings-page-themes") {
                try admitted();_ = AXUIElementPerformAction(category,kAXPressAction as CFString)
                RunLoop.current.run(until:Date().addingTimeInterval(0.1))
            }
        }
        for _ in 0..<18{
            if let e=find(id){_ = AXUIElementPerformAction(e,"AXScrollToVisible"as CFString);RunLoop.current.run(until:Date().addingTimeInterval(0.05))
                let fixed = ["fugue-theme-editor-name","fugue-theme-editor-save","fugue-theme-editor-cancel","fugue-theme-editor-revert"].contains(id)
                let sheet=panel().map{t($0,kAXRoleAttribute)==kAXSheetRole} ?? false
                let top:CGFloat = sheet ? (fixed ? 8:80):56, bottom:CGFloat = sheet ? (fixed ? 8:70):12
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
        guard ![CGMouseButton.left,.right,.center].contains(where:{CGEventSource.buttonState(.combinedSessionState,button:$0)})else{throw Failure(reason:"User pointer gesture active")}
        lastPointer=point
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
    let editing=mode.hasPrefix("edit:")
    if editing {
        let card=try reveal("fugue-theme-light-" + String(mode.dropFirst(5)));guard let r=frame(card)else{throw Failure(reason:"Custom card frame missing")}
        let point=CGPoint(x:r.midX,y:r.midY);try hit(point)
        for type in [CGEventType.mouseMoved,.rightMouseDown,.rightMouseUp]{try admitted();let event=CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:.right)!;event.setIntegerValueField(.mouseEventClickState,value:1);event.post(tap:.cgSessionEventTap)}
        var item:AXUIElement?;phase="card edit menu"
        try wait {
            let focused=v(ax,kAXFocusedUIElementAttribute).map{nodes(unsafeBitCast($0,to:AXUIElement.self))} ?? []
            item=(nodes(card)+all()+focused).first{t($0,kAXRoleAttribute)==kAXMenuItemRole && [t($0,kAXTitleAttribute),t($0,kAXDescriptionAttribute)].contains("Edit…")}
            return item != nil
        }
        guard let item,AXUIElementPerformAction(item,kAXPressAction as CFString) == .success else{throw Failure(reason:"Card Edit action rejected")}
    } else {try click(mode=="chroma-dark" ? "fugue-theme-new-dark":"fugue-theme-new-light")}
    phase="editor name";try wait{find("fugue-theme-editor-name") != nil}
    if mode=="open" || mode=="openPicker" {
        if mode=="openPicker" {try click("fugue-theme-editor-swatch-cursor");try wait{find("fugue-theme-picker-plane") != nil}}
        report["passed"]=true;try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output);print(output.path);return
    }
    if mode.hasPrefix("chroma") {
        if find("fugue-theme-editor-hex-cursor").map({t($0,kAXValueAttribute)}) != "#0969DA" {
            try enter("fugue-theme-editor-hex-cursor","#0969DA")
        }
        try click("fugue-theme-editor-swatch-cursor");phase="Chroma picker"
        let pickerReadyAt=ProcessInfo.processInfo.systemUptime
        try wait{find("fugue-theme-picker-plane") != nil}
        if let focused=v(ax,kAXFocusedUIElementAttribute){
            let field=unsafeBitCast(focused,to:AXUIElement.self)
            report["initialHexRole"]=t(field,kAXRoleAttribute)
            if let rect=frame(field){report["initialHexViewport"]=["width":rect.width,"height":rect.height]}
            if let raw=v(field,kAXSelectedTextRangeAttribute),CFGetTypeID(raw)==AXValueGetTypeID(){
                var range=CFRange();if AXValueGetValue(unsafeBitCast(raw,to:AXValue.self),.cfRange,&range){report["initialHexSelection"]=["location":range.location,"length":range.length]}
            }
        }
        guard let selection=report["initialHexSelection"]as?[String:Int],selection["location"]==0,selection["length"]==0 else{throw Failure(reason:"Initial picker hex selection differs from installed caret-at-start behavior")}
        guard let plane=find("fugue-theme-picker-plane").flatMap(frame),let hue=find("fugue-theme-picker-hue").flatMap(frame),let chroma=find("fugue-theme-picker-chroma").flatMap(frame),let lightness=find("fugue-theme-picker-lightness").flatMap(frame)else{throw Failure(reason:"Picker controls missing")}
        guard abs(plane.width-184)<1,abs(plane.height-184)<1,[hue,chroma,lightness].allSatisfy({abs($0.width-184)<1&&abs($0.height-34)<1})else{throw Failure(reason:"Picker geometry differs from installed control dimensions")}
        report["planeFrame"]=["x":plane.minX,"y":plane.minY,"width":plane.width,"height":plane.height]
        // Reference measurements show the source can still be enlarged at
        // 0.81 s. Compare static pixels only after the same bounded wait.
        while ProcessInfo.processInfo.systemUptime-pickerReadyAt<1.5 {
            try admitted();RunLoop.current.run(until:Date().addingTimeInterval(0.02))
        }
        report["pickerCaptureSettlingSeconds"]=ProcessInfo.processInfo.systemUptime-pickerReadyAt
        if let focused=v(ax,kAXFocusedUIElementAttribute){
            report["settledHexFocusedIdentifier"]=t(unsafeBitCast(focused,to:AXUIElement.self),kAXIdentifierAttribute)
        }
        guard report["settledHexFocusedIdentifier"]as?String=="fugue-theme-picker-hex" else{throw Failure(reason:"Picker lost its initial hex focus while opening")}
        if #available(macOS 15.0,*),CGPreflightScreenCaptureAccess() {
            var content:SCShareableContent?,error:Error?,done=false
            SCShareableContent.getExcludingDesktopWindows(false,onScreenWindowsOnly:true){c,e in content=c;error=e;done=true};try wait{done};if let error{throw error}
            if let w=content?.windows.first(where:{$0.owningApplication?.processID==pid&&$0.frame.contains(CGPoint(x:plane.midX,y:plane.midY))&&$0.frame.width<300}){
                let cfg=SCStreamConfiguration();cfg.width=Int(w.frame.width*2);cfg.height=Int(w.frame.height*2);cfg.includeChildWindows=false;cfg.showsCursor=false;cfg.ignoreShadowsSingleWindow=true;cfg.colorSpaceName=CGColorSpace.sRGB
                var img:CGImage?;done=false;SCScreenshotManager.captureImage(contentFilter:SCContentFilter(desktopIndependentWindow:w),configuration:cfg){i,e in img=i;error=e;done=true};try wait{done};try admitted();if let error{throw error}
                if let img,let bytes=NSBitmapImageRep(cgImage:img).representation(using:.png,properties:[:]){let file=output.deletingPathExtension().appendingPathExtension("png");try bytes.write(to:file);report["screenshot"]=file.path}
                report["popoverFrame"]=["x":w.frame.minX,"y":w.frame.minY,"width":w.frame.width,"height":w.frame.height]
            }
        }
        let referenceURL=URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent("Tests/FugueTests/Fixtures/reference-theme-chroma-picker-1696.json")
        guard let reference=try JSONSerialization.jsonObject(with:Data(contentsOf:referenceURL))as?[String:Any],let sourceSamples=reference["samples"]as?[[String:Any]]else{throw Failure(reason:"Installed picker fixture unavailable")}
        let probes:[(String,CGPoint,UInt32)]=try sourceSamples.map{sample in
            guard let name=sample["name"]as?String,let control=sample["control"]as?String,let hex=sample["expectedHex"]as?String,let expected=UInt32(hex.replacingOccurrences(of:"#",with:""),radix:16)else{throw Failure(reason:"Invalid source picker sample")}
            let point:CGPoint
            if control=="plane",let p=sample["planeUnitPoint"]as?[Double],p.count==2{point=CGPoint(x:plane.midX+p[0]*plane.width/2,y:plane.midY+p[1]*plane.height/2)}
            else if let f=sample["fraction"]as?Double,let r=["hue":hue,"chroma":chroma,"lightness":lightness][control]{point=CGPoint(x:r.minX+8+f*(r.width-16),y:r.minY+26)}
            else{throw Failure(reason:"Invalid source picker coordinate")}
            return(name,point,expected)
        }
        var samples:[[String:Any]]=[]
        for (name,point,expected) in probes {
            phase=name;try hit(point)
            guard ![CGMouseButton.left,.right,.center].contains(where:{CGEventSource.buttonState(.combinedSessionState,button:$0)})else{throw Failure(reason:"User pointer gesture active")}
            lastPointer=point
            for type in [CGEventType.mouseMoved,.leftMouseDown,.leftMouseUp]{try admitted();let ev=CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:.left)!;ev.flags=[];ev.setIntegerValueField(.mouseEventClickState,value:1);ev.post(tap:.cgSessionEventTap)}
            var observed=""
            try wait{
                observed=find("fugue-theme-editor-hex-cursor").map{t($0,kAXValueAttribute)} ?? ""
                report["lastObservedHex"]=observed
                guard let actual=UInt32(observed.replacingOccurrences(of:"#",with:""),radix:16)else{return false}
                return [0,8,16].allSatisfy{abs(Int((actual>>$0)&255)-Int((expected>>$0)&255))<=1}
            }
            samples.append(["name":name,"hex":observed,"expected":String(format:"#%06X",expected)])
        }
        report["sourceControlSamples"]=samples
        try enter("fugue-theme-picker-hex","#123456")
        try wait{find("fugue-theme-editor-hex-cursor").map{t($0,kAXValueAttribute)}=="#123456"}
        try click("fugue-theme-picker-hex");try key(0,[.maskCommand]);try key(51)
        try wait{find("fugue-theme-picker-hex").map{t($0,kAXValueAttribute)}==""}
        try key(6,[.maskCommand])
        try wait{find("fugue-theme-picker-hex").map{t($0,kAXValueAttribute)}=="#123456" && find("fugue-theme-editor-hex-cursor").map{t($0,kAXValueAttribute)}=="#123456"}
        try key(6,[.maskCommand,.maskShift])
        try wait{find("fugue-theme-picker-hex").map{t($0,kAXValueAttribute)}==""}
        try key(6,[.maskCommand])
        try wait{find("fugue-theme-picker-hex").map{t($0,kAXValueAttribute)}=="#123456"}
        report["privateHexUndoPassed"]=true
        try enter("fugue-theme-picker-hex","bad")
        guard find("fugue-theme-editor-hex-cursor").map({t($0,kAXValueAttribute)})=="#123456"else{throw Failure(reason:"Invalid picker hex changed draft color")}
        report["hexValidationPassed"]=true
        try click("fugue-theme-editor-name");try wait{find("fugue-theme-picker-plane")==nil}
        report["outsideClickKeptEditor"]=find("fugue-theme-editor-name") != nil
        try click("fugue-theme-editor-swatch-cursor");try wait{find("fugue-theme-picker-plane") != nil}
        try key(53);phase="Escape cancels picker draft"
        try wait{find("fugue-theme-editor-name")==nil && find("fugue-theme-picker-plane")==nil}
        report["escapeCancelledDraft"]=true
        guard let settings=windows().first(where:{t($0,kAXIdentifierAttribute)=="fugue-settings-window"}),let done=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings removed with draft")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(done,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output);print(output.path);return
    }
    try enter("fugue-theme-editor-name",editing ? "Fugue Editor Revised":"Fugue Editor Native")
    try enter("fugue-theme-editor-hex-background","bad")
    guard let save=find("fugue-theme-editor-save"),(v(save,kAXEnabledAttribute)as?NSNumber)?.boolValue==false else{throw Failure(reason:"Invalid hex did not disable Save")}
    try enter("fugue-theme-editor-hex-background",editing ? "#DDEEFF":"#F0E0D0")
    if mode=="cancel" {
        phase="native swatch swap"
        let source=try reveal("fugue-theme-editor-swatch-background"),target=try reveal("fugue-theme-editor-swatch-ansi-0")
        guard let a=frame(source),let b=frame(target)else{throw Failure(reason:"Swatch drag frames missing")}
        let start=CGPoint(x:a.midX,y:a.midY),end=CGPoint(x:b.midX,y:b.midY);try hit(start);try hit(end)
        var held=false,last=start
        do {
            defer {if held {let up=CGEvent(mouseEventSource:nil,mouseType:.leftMouseUp,mouseCursorPosition:last,mouseButton:.left)!;up.post(tap:.cgSessionEventTap)}}
            for type in [CGEventType.mouseMoved,.leftMouseDown]{try admitted();let event=CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:start,mouseButton:.left)!;event.flags=[];event.setIntegerValueField(.mouseEventClickState,value:1);event.post(tap:.cgSessionEventTap)}
            held=true;RunLoop.current.run(until:Date().addingTimeInterval(0.1))
            for step in 1...16 {try admitted();let f=Double(step)/16;last=CGPoint(x:start.x+(end.x-start.x)*f,y:start.y+(end.y-start.y)*f);let event=CGEvent(mouseEventSource:nil,mouseType:.leftMouseDragged,mouseCursorPosition:last,mouseButton:.left)!;event.flags=[];event.post(tap:.cgSessionEventTap);RunLoop.current.run(until:Date().addingTimeInterval(0.025))}
        }
        try wait { find("fugue-theme-editor-hex-background").map{t($0,kAXValueAttribute)}=="#24292F" && find("fugue-theme-editor-hex-ansi-0").map{t($0,kAXValueAttribute)}=="#F0E0D0" }
        report["nativeSwatchSwapPassed"]=true
        try click("fugue-theme-editor-revert");phase="revert"
        try wait{find("fugue-theme-editor-name").map{t($0,kAXValueAttribute)}=="Untitled Light Theme" && find("fugue-theme-editor-hex-background").map{t($0,kAXValueAttribute)}=="#FFFFFF"}
        try click("fugue-theme-editor-swatch-background");phase="native Chroma popover"
        try wait{find("fugue-theme-picker-plane") != nil}
        try click("fugue-theme-editor-name");try wait{find("fugue-theme-picker-plane")==nil}
        report["nativeChromaPopoverPassed"]=true
        try enter("fugue-theme-editor-name","Discarded Theme");try key(13,[.maskCommand])
        phase="Command-W cancels only editor";try wait{find("fugue-theme-editor-name")==nil}
    } else {
        if let toggle=find("fugue-theme-editor-automatic"),(v(toggle,kAXValueAttribute)as?NSNumber)?.boolValue == true {try click("fugue-theme-editor-automatic")}
        try click("fugue-theme-editor-show-extended")
        try enter("fugue-theme-editor-hex-extended-42",editing ? "#654321":"#123456")
        report["name"]=editing ? "Fugue Editor Revised":"Fugue Editor Native";report["extended42"]=editing ? "#654321":"#123456"
        if #available(macOS 15.0,*) {
            var content:SCShareableContent?,error:Error?,done=false;SCShareableContent.getExcludingDesktopWindows(false,onScreenWindowsOnly:true){c,e in content=c;error=e;done=true};try wait{done};if let error{throw error}
            if let p=panel(),let f=frame(p),let window=content?.windows.first(where:{$0.owningApplication?.processID==pid && abs($0.frame.minX-f.minX)<2 && abs($0.frame.minY-f.minY)<2 && abs($0.frame.width-f.width)<2}){
                let config=SCStreamConfiguration();config.width=Int(f.width*2);config.height=Int(f.height*2);config.showsCursor=false;config.ignoreShadowsSingleWindow=true;config.colorSpaceName=CGColorSpace.sRGB
                var shot:CGImage?;done=false;SCScreenshotManager.captureImage(contentFilter:SCContentFilter(desktopIndependentWindow:window),configuration:config){i,e in shot=i;error=e;done=true};try wait{done};if let error{throw error}
                if let shot,let png=NSBitmapImageRep(cgImage:shot).representation(using:.png,properties:[:]){let file=output.deletingPathExtension().appendingPathExtension("png");try png.write(to:file);report["screenshot"]=file.path}
            }
        }
        try click("fugue-theme-editor-save");phase="saved editor dismissed";try wait{find("fugue-theme-editor-name")==nil}
    }
    guard let settings=windows().first(where:{t($0,kAXIdentifierAttribute)=="fugue-settings-window"}),let done=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Parent Settings was closed with the editor")}
    try admitted();guard AXUIElementPerformAction(unsafeBitCast(done,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
    report["passed"]=true;try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output);print(output.path)
}
do{try run()}catch{print(error);exit(1)}
