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
    guard (CommandLine.arguments.count==4 || (CommandLine.arguments.count==5 && (CommandLine.arguments[3]=="session" || CommandLine.arguments[3].hasPrefix("file-config-")))),let pid=Int32(CommandLine.arguments[1]),let app=NSRunningApplication(processIdentifier:pid),app.bundleIdentifier=="local.fugue.debug",
          app.bundleURL?.resolvingSymlinksInPath().path==FileManager.default.currentDirectoryPath+"/.cache/debug/FugueDebug.app",AXIsProcessTrusted()else{throw Failure(reason:"Explicit owned debug app required")}
    let output=URL(fileURLWithPath:CommandLine.arguments[2]),mode=CommandLine.arguments[3],ax=AXUIElementCreateApplication(pid);AXUIElementSetMessagingTimeout(ax,1)
    var phase="initial",report:[String:Any]=["pid":pid,"mode":mode]
    defer {
        report["phase"]=phase
        if report["passed"]==nil{report["passed"]=false}
        if report["passed"]as?Bool != true {
            report["settingsDiagnostics"]=(v(ax,kAXWindowsAttribute)as?[AXUIElement] ?? []).filter{t($0,kAXIdentifierAttribute)=="fugue-settings-window"}.flatMap(nodes).filter{t($0,kAXIdentifierAttribute).hasPrefix("fugue-settings")}.map{["role":t($0,kAXRoleAttribute),"id":t($0,kAXIdentifierAttribute),"title":t($0,kAXTitleAttribute),"value":t($0,kAXValueAttribute),"description":t($0,kAXDescriptionAttribute)]}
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
                let fixed = ["fugue-theme-editor-name","fugue-theme-editor-save","fugue-theme-editor-cancel","fugue-theme-editor-revert","fugue-shortcut-save"].contains(id)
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
    func click(_ id:String,fraction:Double?=nil)throws{
        let e=try reveal(id)
        var previous:CGRect?,stableSince=Date(),point=CGPoint.zero,ready=false
        let deadline=Date().addingTimeInterval(2)
        while !ready,Date()<deadline {
            try admitted();guard let box=frame(e)else{throw Failure(reason:"Editor control frame missing")}
            if previous != box{previous=box;stableSince=Date()}
            point=CGPoint(x:fraction.map{box.minX+8+(box.width-16)*$0} ?? box.midX,y:box.midY)
            var target:AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x),Float(point.y),&target) == .success {
                var cursor=target,matched=false
                for _ in 0..<10 {
                    guard let node=cursor else{break}
                    if CFEqual(node,e) || t(node,kAXIdentifierAttribute)==id{matched=true;break}
                    cursor=v(node,kAXParentAttribute).map{unsafeBitCast($0,to:AXUIElement.self)}
                }
                ready=matched && Date().timeIntervalSince(stableSince)>=0.10
            }
            if !ready{RunLoop.current.run(until:Date().addingTimeInterval(0.02))}
        }
        guard ready else{throw Failure(reason:"Control did not settle under its physical click: "+id)}
        try hit(point)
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

    func choose(_ id:String,_ title:String)throws {
        try click(id)
        func choices()->[AXUIElement] {
            let matches:(AXUIElement)->Bool={t($0,kAXRoleAttribute)==kAXMenuItemRole && t($0,kAXTitleAttribute)==title}
            // Foreground and Background have identical option titles. Prefer
            // the menu owned by the clicked popup, never a sibling's cached menu.
            if let popup=find(id) {
                let local=nodes(popup).filter(matches)
                if !local.isEmpty{return local}
            }
            let global=all().filter(matches)
            return global.count==1 ? global:[]
        }
        try wait{!choices().isEmpty}
        guard let item=choices().first else{throw Failure(reason:"Menu item missing: "+title)}
        try admitted();guard AXUIElementPerformAction(item,kAXPressAction as CFString) == .success else{throw Failure(reason:"Menu choice failed: "+title)}
        try wait{find(id).map{t($0,kAXValueAttribute)}==title}
    }
    guard let settings=windows().first(where:{t($0,kAXIdentifierAttribute)=="fugue-settings-window"}),let bounds=frame(settings),abs(bounds.width-740)<1,abs(bounds.height-572)<1 else{throw Failure(reason:"Settings window must match the 740×572 source frame")}
    func page()->String{find("fugue-settings-page-title").map{t($0,kAXValueAttribute)} ?? ""}
    @available(macOS 15.0, *)
    func captureSettings(_ name:String)throws {
        try admitted();guard CGPreflightScreenCaptureAccess()else{throw Failure(reason:"Capture permission absent")}
        var content:SCShareableContent?,done=false,error:Error?
        SCShareableContent.getExcludingDesktopWindows(false,onScreenWindowsOnly:true){value,e in content=value;error=e;done=true};try wait{done};if let error{throw error}
        guard let window=content?.windows.first(where:{$0.owningApplication?.processID==pid && abs($0.frame.width-bounds.width)<2 && abs($0.frame.height-bounds.height)<2})else{throw Failure(reason:"Owned settings capture missing")}
        let config=SCStreamConfiguration();config.width=Int(bounds.width*2);config.height=Int(bounds.height*2);config.showsCursor=false;config.ignoreShadowsSingleWindow=true;config.colorSpaceName=CGColorSpace.sRGB
        var result:CGImage?;done=false
        SCScreenshotManager.captureImage(contentFilter:SCContentFilter(desktopIndependentWindow:window),configuration:config){value,e in result=value;error=e;done=true};try wait{done};if let error{throw error}
        guard let result,let data=NSBitmapImageRep(cgImage:result).representation(using:.png,properties:[:])else{throw Failure(reason:"Settings image unavailable")}
        let path=output.deletingLastPathComponent().appendingPathComponent(name+".png");try data.write(to:path);report[name+"Image"]=path.path
    }
    func clickElement(_ element:AXUIElement)throws {
        try admitted();guard let box=frame(element)else{throw Failure(reason:"Native button frame missing")}
        let point=CGPoint(x:box.midX,y:box.midY);try hit(point)
        guard ![CGMouseButton.left,.right,.center].contains(where:{CGEventSource.buttonState(.combinedSessionState,button:$0)})else{throw Failure(reason:"User pointer gesture active")}
        lastPointer=point
        for type in [CGEventType.mouseMoved,.leftMouseDown,.leftMouseUp]{try admitted();let e=CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:.left)!;e.flags=[];e.setIntegerValueField(.mouseEventClickState,value:1);e.post(tap:.cgSessionEventTap)}
        RunLoop.current.run(until:Date().addingTimeInterval(0.12))
    }
    func alertButton(_ title:String)throws {
        try wait{all().contains{t($0,kAXRoleAttribute)==kAXButtonRole && [t($0,kAXTitleAttribute),t($0,kAXDescriptionAttribute)].contains(title)}}
        guard let e=all().first(where:{t($0,kAXRoleAttribute)==kAXButtonRole && [t($0,kAXTitleAttribute),t($0,kAXDescriptionAttribute)].contains(title)})else{throw Failure(reason:"Alert button missing")}
        try clickElement(e)
    }
    func closeSettings()throws {
        guard let panel=windows().first(where:{t($0,kAXIdentifierAttribute)=="fugue-settings-window"}),let close=v(panel,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
    }
    if mode=="parity-completion" {
        func historyButton(_ label:String)throws {
            guard let button=all().first(where:{[t($0,kAXDescriptionAttribute),t($0,kAXTitleAttribute),t($0,kAXHelpAttribute)].contains(label) && (v($0,kAXEnabledAttribute)as?NSNumber)?.boolValue==true})else{
                throw Failure(reason:"History button missing: "+label)
            }
            try admitted()
            guard AXUIElementPerformAction(button,kAXPressAction as CFString) == .success else{
                throw Failure(reason:"History action failed: "+label)
            }
        }
        try click("fugue-settings-page-interface");try wait{page()=="Interface"}
        try click("fugue-customize-pane-behavior");try wait{page()=="Pane Behavior"}
        try historyButton("Back");try wait{page()=="Interface"}
        try historyButton("Forward");try wait{page()=="Pane Behavior"}
        report["paneBehaviorHistoryPassed"]=true

        for (id,desired) in [("fugue-focus-follows-mouse",true),("fugue-highlight-active-pane",true)] {
            let control=try reveal(id)
            if (v(control,kAXValueAttribute)as?NSNumber)?.boolValue != desired{try click(id)}
            try wait{find(id).flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==desired}
        }
        try choose("fugue-active-pane-highlight-animation","Move")
        if #available(macOS 15.0,*){try captureSettings("pane-behavior-settings")}
        report["paneBehaviorConfigured"]=true

        try click("fugue-settings-page-terminal");try wait{page()=="Terminal"}
        _ = try reveal("fugue-selection-preview")
        let copyAnim=try reveal("fugue-play-animation-on-copy")
        guard (v(copyAnim,kAXValueAttribute)as?NSNumber)?.boolValue==true else{
            throw Failure(reason:"Play animation on copy should default to true")
        }
        if #available(macOS 15.0,*){try captureSettings("terminal-selection-preview")}
        report["selectionPreviewVerified"]=true

        let shaderToggle=try reveal("fugue-cursor-shaders")
        if (v(shaderToggle,kAXValueAttribute)as?NSNumber)?.boolValue != true{try click("fugue-cursor-shaders")}
        try wait{find("fugue-cursor-shaders").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==true}
        try choose("fugue-cursor-shader","Blaze")
        if #available(macOS 15.0,*){try captureSettings("terminal-cursor-shaders")}
        report["cursorShadersConfigured"]=true

        try click("fugue-settings-page-developer");try wait{page()=="Developer"}
        let devToggle=try reveal("fugue-developer-enabled")
        if (v(devToggle,kAXValueAttribute)as?NSNumber)?.boolValue != true{try click("fugue-developer-enabled")}
        try wait{find("fugue-developer-enabled").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==true}

        try closeSettings();report["passed"]=true;return
    }
    if mode=="hint-off" || mode=="hint-on" {
        try click("fugue-settings-page-terminal");try wait{page()=="Terminal"}
        let desired=mode=="hint-on"
        let toggle=try reveal("fugue-key-sequence-hints")
        guard let current=(v(toggle,kAXValueAttribute)as?NSNumber)?.boolValue else{throw Failure(reason:"Hint switch value missing")}
        if current != desired{try click("fugue-key-sequence-hints")}
        try wait{find("fugue-key-sequence-hints").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==desired}
        report["hintSwitchValue"]=desired
        try closeSettings();report["passed"]=true;return
    }
    if mode=="shortcut-discovery" {
        try click("fugue-settings-page-shortcuts");try wait{page()=="Shortcuts"}
        try enter("fugue-shortcuts-filter","navigation/j")
        try wait{all().contains{t($0,kAXIdentifierAttribute).hasPrefix("fugue-shortcut-mode-binding-navigation.")}}
        guard find("fugue-shortcut-newTab")==nil else{throw Failure(reason:"Mode-qualified query included root rows")}
        report["modeQualifiedSearchPassed"]=true
        try enter("fugue-shortcuts-filter","root/cmd+k")
        try wait{find("fugue-shortcut-forwardKey") != nil}
        guard let row=find("fugue-shortcut-forwardKey"),t(row,kAXValueAttribute)=="⌘K",t(row,kAXDescriptionAttribute)=="Change the shortcut for Send Key to Server"else{throw Failure(reason:"Function binding is not shown with source action metadata")}
        report["functionSearchPassed"]=true
        if #available(macOS 15.0,*){try captureSettings("shortcut-function-discovery")}
        try closeSettings();report["passed"]=true;return
    }
    if mode=="action-arguments" {
        try click("fugue-settings-page-shortcuts");try wait{page()=="Shortcuts"}
        try enter("fugue-shortcuts-filter","cmd+y")
        let expected="arguments for \"work_tab\": \"index\" must be integer, not string"
        try wait{all().contains{t($0,kAXIdentifierAttribute).hasPrefix("fugue-shortcut-argument-warning-") && t($0,kAXValueAttribute)==expected}}
        guard let row=all().first(where:{t($0,kAXIdentifierAttribute).hasPrefix("fugue-shortcut-argument-warning-") && t($0,kAXValueAttribute)==expected})else{throw Failure(reason:"Inline argument warning missing")}
        _ = AXUIElementPerformAction(row,"AXScrollToVisible"as CFString)
        report["inlineArgumentWarningPassed"]=true
        if #available(macOS 15.0,*){try captureSettings("action-argument-warning")}
        try closeSettings();report["passed"]=true;return
    }
    if mode=="developer-scrolled-visual" {
        try click("fugue-settings-page-developer");try wait{page()=="Developer"}
        try click("fugue-developer-enabled");try wait{find("fugue-developer-details") != nil}
        try click("fugue-developer-details");_ = try reveal("fugue-developer-copy-endpoint")
        if #available(macOS 15.0,*){try captureSettings("developer-scrolled-titlebar")}
        report["passed"]=true;try closeSettings();return
    }
    if mode=="developer-details" {
        try click("fugue-settings-page-developer");try wait{page()=="Developer"}
        guard find("fugue-developer-endpoint")==nil else{throw Failure(reason:"Developer detail leaked while off")}
        try click("fugue-developer-enabled");try wait{find("fugue-developer-details") != nil}
        try click("fugue-developer-details");try wait{find("fugue-developer-installation-text") != nil}
        let pasteboard=NSPasteboard.general
        let saved=pasteboard.pasteboardItems?.map{item in item.types.compactMap{type -> (NSPasteboard.PasteboardType,Data)? in item.data(forType:type).map{(type,$0)}}} ?? []
        var ownedChange:Int?
        defer{if let change=ownedChange,pasteboard.changeCount==change{pasteboard.clearContents();pasteboard.writeObjects(saved.map{values in let item=NSPasteboardItem();for(type,data)in values{item.setData(data,forType:type)};return item})}}
        var change=pasteboard.changeCount;try click("fugue-developer-copy-endpoint");try wait{pasteboard.changeCount != change};ownedChange=pasteboard.changeCount
        guard let endpoint=pasteboard.string(forType:.string),endpoint.hasPrefix("unix:///")else{throw Failure(reason:"Copied endpoint missing")};report["copiedEndpoint"]=endpoint
        change=pasteboard.changeCount;try click("fugue-developer-copy-details");try wait{pasteboard.changeCount != change};ownedChange=pasteboard.changeCount
        guard let details=pasteboard.string(forType:.string),details.contains(endpoint),details.contains("FuguePTYLauncher"),details.contains("Contents/Resources/bin/fugue")else{throw Failure(reason:"Copied installation details missing")}
        report["copiedDetailsPassed"]=true
        if #available(macOS 15.0,*){try captureSettings("developer-local-details")}
        try click("fugue-developer-enabled");try wait{find("fugue-developer-endpoint")==nil}
        try closeSettings();report["passed"]=true;return
    }
    if mode=="session-naming-on" || mode=="session-naming-off" {
        try click("fugue-settings-page-integrations");try wait{page()=="Integrations"}
        let desired=mode=="session-naming-on"
        try wait{find("fugue-agent-session-naming").flatMap{v($0,kAXEnabledAttribute)as?NSNumber}?.boolValue==true}
        if find("fugue-agent-session-naming").flatMap({v($0,kAXValueAttribute)as?NSNumber})?.boolValue != desired{try click("fugue-agent-session-naming")}
        try wait{find("fugue-agent-session-naming").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==desired && find("fugue-agent-session-naming").flatMap{v($0,kAXEnabledAttribute)as?NSNumber}?.boolValue==true}
        if #available(macOS 15.0,*){try captureSettings(mode)}
        report["namingSwitchPassed"]=true;try closeSettings();report["passed"]=true;return
    }
    if mode=="agent-integrations-update" {
        try click("fugue-settings-page-integrations");try wait{page()=="Integrations"}
        try wait{find("fugue-agent-integrations-refresh").flatMap{v($0,kAXEnabledAttribute)as?NSNumber}?.boolValue==true}
        try click("fugue-agent-integrations-refresh");try wait{find("fugue-agent-integrations-update") != nil}
        try click("fugue-agent-integrations-update");try wait{find("fugue-agent-integrations-update")==nil && find("fugue-agent-integrations-refresh").flatMap{v($0,kAXEnabledAttribute)as?NSNumber}?.boolValue==true}
        guard find("fugue-agent-integration-error")==nil else{throw Failure(reason:"Integration repair failed")}
        report["actualIntegrationUpdatePassed"]=true
        try closeSettings();report["passed"]=true;return
    }
    if mode=="agent-integrations-enable" || mode=="agent-integrations-remove" {
        try click("fugue-settings-page-integrations");try wait{page()=="Integrations"}
        let desired=mode=="agent-integrations-enable"
        try wait{find("fugue-agent-integrations-enabled").flatMap{v($0,kAXEnabledAttribute)as?NSNumber}?.boolValue==true}
        guard let control=find("fugue-agent-integrations-enabled"),let current=(v(control,kAXValueAttribute)as?NSNumber)?.boolValue else{throw Failure(reason:"Integration switch missing")}
        if current != desired{try click("fugue-agent-integrations-enabled")}
        try wait{find("fugue-agent-integrations-enabled").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==desired && find("fugue-agent-integrations-enabled").flatMap{v($0,kAXEnabledAttribute)as?NSNumber}?.boolValue==true}
        guard find("fugue-agent-integration-error")==nil else{throw Failure(reason:"Integration reported an error")}
        if desired{try wait{find("fugue-agent-status-claude") != nil && find("fugue-agent-status-codex") != nil}}
        if #available(macOS 15.0,*){try captureSettings(mode)}
        report["actualIntegrationSwitchPassed"]=true
        try closeSettings();report["passed"]=true;return
    }
    if mode=="notifications-main" || mode=="notifications-policy" || mode=="notifications-details" || mode=="notifications-enable" {
        try click("fugue-settings-page-notifications");try wait{page()=="Notifications"}
        func setSwitch(_ id:String,_ desired:Bool)throws {
            let control=try reveal(id)
            guard let current=(v(control,kAXValueAttribute)as?NSNumber)?.boolValue else{throw Failure(reason:"Notification switch value missing: "+id)}
            if current != desired{try click(id)}
            try wait{find(id).flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==desired}
        }
        if mode=="notifications-details" {
            for state in ["working","blocked","error","done"] {
                try click("fugue-activity-policy-"+state);try wait{page()==state.capitalized}
                let prefix="fugue-activity-policy-"+state
                try setSwitch(prefix+"-enabled",false)
                try wait{find(prefix+"-tabs")==nil && find(prefix+"-sound-choice")==nil}
                if state=="working",#available(macOS 15.0,*){try captureSettings("notifications-disabled-state")}
                try setSwitch(prefix+"-enabled",true)
                try wait{find(prefix+"-tabs") != nil}
                try setSwitch(prefix+"-sound",true)
                let picker=try reveal(prefix+"-sound-choice")
                let expected=["working":"Loading","blocked":"Attention","error":"Error","done":"Success"][state]!
                guard t(picker,kAXValueAttribute)==expected else{throw Failure(reason:"Wrong default sound for "+state)}
                try click(prefix+"-sound-choice")
                let choices=["Attention","Warning","Error","Success","Ready","Loading","Tap"]
                let items=nodes(ax).filter{t($0,kAXRoleAttribute)==kAXMenuItemRole && choices.contains(t($0,kAXTitleAttribute))}
                guard choices.allSatisfy({name in items.contains{t($0,kAXTitleAttribute)==name}}),let ready=items.first(where:{t($0,kAXTitleAttribute)=="Ready"})else{throw Failure(reason:"Sound choices missing")}
                try admitted();_ = AXUIElementPerformAction(ready,kAXPressAction as CFString)
                try wait{find(prefix+"-sound-choice").map{t($0,kAXValueAttribute)}=="Ready"}
                try click(prefix+"-play")
                if state=="blocked" {
                    if #available(macOS 15.0,*){try captureSettings("notifications-sound-policy")}
                    try setSwitch(prefix+"-enabled",false)
                }
                try history("Back");try wait{page()=="Notifications"}
            }
            report["allStateEnableSoundAndPreviewControlsPassed"]=true
        }else if mode=="notifications-enable" {
            try click("fugue-activity-policy-blocked");try wait{page()=="Blocked"}
            try setSwitch("fugue-activity-policy-blocked-enabled",true)
            report["blockedStatusReenabled"]=true
        }else if mode=="notifications-main" {
            try click("fugue-notification-position-top-left")
            try wait{find("fugue-notification-position-top-left").map{t($0,kAXValueAttribute)}=="Selected"}
            try setSwitch("fugue-activity-sounds",false)
            try setSwitch("fugue-activity-notifications",false)
            try setSwitch("fugue-activity-idle",false)
            try setSwitch("fugue-activity-processes",false)
            report["positionAndMasterControlsPassed"]=true
        }else{
            try click("fugue-activity-policy-blocked");try wait{page()=="Blocked"}
            try setSwitch("fugue-activity-policy-blocked-tabs",false)
            try setSwitch("fugue-activity-policy-blocked-dock-badge",false)
            if #available(macOS 15.0,*){try captureSettings("notifications-blocked-policy")}
            try history("Back");try wait{page()=="Notifications"}
            try setSwitch("fugue-activity-idle",true)
            try setSwitch("fugue-activity-processes",true)
            try setSwitch("fugue-terminal-notifications",false)
            report["policyNavigationAndSwitchesPassed"]=true
        }
        if #available(macOS 15.0,*){try captureSettings(mode)}
        try closeSettings();report["passed"]=true;return
    }
    if mode.hasPrefix("keymap-presentation") {
        if mode != "keymap-presentation-palette" {
        try click("fugue-settings-page-shortcuts");try wait{page()=="Shortcuts"}
        func workRow()->Bool {all().contains{t($0,kAXDescriptionAttribute)=="Change the shortcut for Work Tab"}}
        if mode=="keymap-presentation" {
            try enter("fugue-shortcuts-filter","cmd+[KeyY]");try wait{workRow()}
            report["physicalSearchPassed"]=true
            try enter("fugue-shortcuts-filter","cmd+y");try wait{!workRow()}
            try enter("fugue-shortcuts-filter","ctrl+b>f12");try wait{workRow()}
            report["sequenceFunctionSearchPassed"]=true
        }
        try enter("fugue-shortcuts-filter","navigation")
        report["modeDiagnostics"]=all().filter{t($0,kAXIdentifierAttribute).hasPrefix("fugue-shortcut")}.map{["role":t($0,kAXRoleAttribute),"identifier":t($0,kAXIdentifierAttribute),"value":t($0,kAXValueAttribute),"description":t($0,kAXDescriptionAttribute)]}
        if #available(macOS 15.0,*){try captureSettings("keymap-mode-before-reveal")}
        _ = try reveal("fugue-shortcut-mode-blocked-navigation")
        let texts=all().map{t($0,kAXValueAttribute)}.joined(separator:"\n")
        guard texts.contains("Keys this mode doesn’t bind do what they do outside it."),texts.contains("⌘W")else{throw Failure(reason:"Mode fallback or blocked-key description missing")}
        guard all().contains(where:{t($0,kAXIdentifierAttribute).hasPrefix("fugue-shortcut-mode-binding-navigation.")})else{throw Failure(reason:"Mode binding rows missing")}
        if #available(macOS 15.0,*){try captureSettings("keymap-mode-section")}
        report["modeSectionPassed"]=true
        }
        try closeSettings();try wait{!windows().contains{t($0,kAXIdentifierAttribute)=="fugue-settings-window"}}
        try key(35,[.maskCommand,.maskShift]);try wait{find("command-search") != nil}
        func query(_ text:String)throws {
            guard let search=find("command-search")else{throw Failure(reason:"Palette search missing")}
            try admitted();_ = AXUIElementSetAttributeValue(search,kAXFocusedAttribute as CFString,kCFBooleanTrue)
            try key(0,[.maskCommand])
            for c in text.utf16{for down in [true,false]{try admitted();let e=CGEvent(keyboardEventSource:nil,virtualKey:0,keyDown:down)!;e.flags=[];e.keyboardSetUnicodeString(stringLength:1,unicodeString:[c]);e.post(tap:.cgSessionEventTap)}}
            try wait{find("command-search").map{t($0,kAXValueAttribute)}==text}
        }
        try query("New tab")
        try wait{find("fugue-palette-action-New tab") != nil}
        guard let row=find("fugue-palette-action-New tab")else{throw Failure(reason:"Native palette row missing")}
        let rowText=nodes(row).map{t($0,kAXValueAttribute)+" "+t($0,kAXDescriptionAttribute)}.joined(separator:"\n")
        report["nativePaletteRowText"]=rowText
        guard rowText.contains("⌘K"),!rowText.contains("⌘T")else{throw Failure(reason:"Palette shortcut differs from its configured key")}
        report["nativePaletteShortcutPassed"]=true
        try query("Needs Arguments")
        guard !all().contains(where:{t($0,kAXIdentifierAttribute).hasPrefix("fugue-palette-action-configured.")})else{throw Failure(reason:"Argument-only action appeared in palette")}
        try query("dashboard")
        try wait{all().contains{t($0,kAXIdentifierAttribute).hasPrefix("fugue-palette-action-configured.")}}
        let palette=all().map{t($0,kAXValueAttribute)+" "+t($0,kAXDescriptionAttribute)}.joined(separator:"\n")
        guard palette.contains("Work Tab"),palette.contains("Open the daily workspace"),palette.contains("⌘[KeyY]")else{throw Failure(reason:"Palette custom metadata or key label missing")}
        report["customPaletteSearchPassed"]=true
        report["passed"]=true;return
    }
    if mode.hasPrefix("file-config-") {
        guard CommandLine.arguments.count==5 else{throw Failure(reason:"Owned configuration path missing")}
        let configuration=URL(fileURLWithPath:CommandLine.arguments[4]).standardizedFileURL
        guard configuration.deletingLastPathComponent()==output.deletingLastPathComponent().standardizedFileURL else{throw Failure(reason:"Configuration must belong to this private session")}
        func bound(_ label:String)->AXUIElement? {
            all().first{t($0,kAXRoleAttribute)==kAXButtonRole && t($0,kAXDescriptionAttribute)=="Change the shortcut for New Tab" && t($0,kAXValueAttribute)==label}
        }
        func configurationChoice(_ title:String)throws {
            let matches=all().filter{t($0,kAXIdentifierAttribute)=="fugue-shortcuts-configuration"}
            report["configurationControlDiagnostics"]=matches.map{["role":t($0,kAXRoleAttribute),"description":t($0,kAXDescriptionAttribute),"frame":frame($0).map{NSStringFromRect($0)} ?? "missing"]}
            guard let menu=matches.first(where:{[kAXMenuButtonRole,kAXPopUpButtonRole,kAXButtonRole].contains(t($0,kAXRoleAttribute))}) ?? matches.first else{throw Failure(reason:"Configuration menu missing")}
            try admitted();guard AXUIElementPerformAction(menu,kAXPressAction as CFString) == .success else{throw Failure(reason:"Configuration press failed")}
            try wait{all().contains{t($0,kAXRoleAttribute)==kAXMenuItemRole && t($0,kAXTitleAttribute)==title}}
            guard let item=all().first(where:{t($0,kAXRoleAttribute)==kAXMenuItemRole && t($0,kAXTitleAttribute)==title})else{throw Failure(reason:"Exact configuration choice missing")}
            try clickElement(item)
        }
        if page() != "Shortcuts"{try click("fugue-settings-page-shortcuts");try wait{page()=="Shortcuts"}}
        if find("fugue-shortcuts-filter").map({t($0,kAXValueAttribute)}) != "New Tab"{try enter("fugue-shortcuts-filter","New Tab")}
        if mode=="file-config-prepare" {
            guard let original=bound("⌘T"),bound("⌘K") != nil else{throw Failure(reason:"Default and file bindings not both present")}
            try clickElement(original)
            try wait{guard let e=find("fugue-shortcut-recorder"),let f=v(ax,kAXFocusedUIElementAttribute)else{return false};return CFEqual(e,f)}
            try key(16,[.maskCommand]);try wait{find("fugue-shortcut-recorder")==nil && bound("⌘Y") != nil}
            guard bound("⌘K") != nil,bound("⌘T")==nil else{throw Failure(reason:"GUI edit erased file binding or kept removed default")}
            report["guiFileMergePassed"]=true
            if #available(macOS 15.0,*){try captureSettings("file-before-configuration")}
            let pasteboard=NSPasteboard.general
            let saved=pasteboard.pasteboardItems?.map{item in item.types.compactMap{type -> (NSPasteboard.PasteboardType,Data)? in item.data(forType:type).map{(type,$0)}}} ?? []
            var ownedChange:Int?
            defer{if let change=ownedChange,pasteboard.changeCount==change{pasteboard.clearContents();pasteboard.writeObjects(saved.map{values in let item=NSPasteboardItem();for(type,data)in values{item.setData(data,forType:type)};return item})}}
            var change=pasteboard.changeCount
            try configurationChoice("Copy Configuration File Path")
            try wait{pasteboard.changeCount != change};ownedChange=pasteboard.changeCount
            guard let copiedPath=pasteboard.string(forType:.string),URL(fileURLWithPath:copiedPath).resolvingSymlinksInPath()==configuration.resolvingSymlinksInPath() else{throw Failure(reason:"Copied configuration path differs")}
            report["copyPathPassed"]=true
            change=pasteboard.changeCount;try configurationChoice("Copy Shortcuts as Lua")
            try wait{pasteboard.changeCount != change};ownedChange=pasteboard.changeCount
            guard let text=pasteboard.string(forType:.string),text.contains("fugue.bind(\"cmd+y\", \"client.tab.new\")"),text.contains("fugue.unbind(\"cmd+t\", \"client.tab.new\")"),!text.contains("cmd+k")else{throw Failure(reason:"Lua export is not a GUI-only delta")}
            let exported=output.deletingLastPathComponent().appendingPathComponent("gui-export.lua");try text.write(to:exported,atomically:true,encoding:.utf8)
            report["copyLuaPassed"]=true;report["exportedLua"]=exported.path
            if #available(macOS 15.0,*){try captureSettings("file-gui-bindings")}
        }else if mode=="file-config-reload" {
            guard let bar=v(ax,kAXMenuBarAttribute),let reload=nodes(unsafeBitCast(bar,to:AXUIElement.self)).first(where:{t($0,kAXRoleAttribute)==kAXMenuItemRole && t($0,kAXTitleAttribute)=="Reload Config"})else{throw Failure(reason:"View Reload Config action missing")}
            try admitted();guard AXUIElementPerformAction(reload,kAXPressAction as CFString) == .success else{throw Failure(reason:"Reload Config action failed")}
            try wait{bound("⌘Z") != nil && bound("⌘Y") != nil && bound("⌘K")==nil}
            report["reloadKeptGuiDeltaPassed"]=true
        }else if mode=="file-config-reset" {
            try configurationChoice("Reset All…");try alertButton("Reset All")
            try wait{!all().contains{t($0,kAXRoleAttribute)==kAXSheetRole} && bound("⌘T") != nil && bound("⌘Z") != nil && bound("⌘Y")==nil}
            report["resetKeptFileBindingsPassed"]=true
            if #available(macOS 15.0,*){try captureSettings("file-after-gui-reset")}
        }else{throw Failure(reason:"Unknown file configuration phase")}
        try closeSettings();report["passed"]=true;return
    }
    if ["shortcut-row-reset","shortcut-transfer-reset-all"].contains(mode) {
        if page() != "Shortcuts"{try click("fugue-settings-page-shortcuts");try wait{page()=="Shortcuts"}}
        if find("fugue-shortcuts-filter").map({t($0,kAXValueAttribute)}) != "New Tab"{try enter("fugue-shortcuts-filter","New Tab")}
        if mode=="shortcut-row-reset" {
            guard let binding=find("fugue-shortcut-newTab"),let box=frame(binding)else{throw Failure(reason:"Recorded binding unavailable")}
            let point=CGPoint(x:box.midX,y:box.midY);try hit(point)
            guard ![CGMouseButton.left,.right,.center].contains(where:{CGEventSource.buttonState(.combinedSessionState,button:$0)})else{throw Failure(reason:"User pointer gesture active")}
            lastPointer=point
            for kind in [CGEventType.mouseMoved,.rightMouseDown,.rightMouseUp]{try admitted();let e=CGEvent(mouseEventSource:nil,mouseType:kind,mouseCursorPosition:point,mouseButton:.right)!;e.flags=[];e.setIntegerValueField(.mouseEventClickState,value:1);e.post(tap:.cgSessionEventTap)}
            try wait{all().contains{t($0,kAXRoleAttribute)==kAXMenuItemRole && t($0,kAXTitleAttribute)=="Reset to Default"}}
            let explanation=all().filter{t($0,kAXRoleAttribute)==kAXMenuItemRole}.map{t($0,kAXTitleAttribute)}.first{$0.contains("stays taken from")}
            guard let explanation,explanation.contains("⌘D stays taken from Split Pane Right until you reset that too.")else{throw Failure(reason:"Independent reset explanation missing")}
            report["resetExplanation"]=explanation
            guard let reset=all().first(where:{t($0,kAXRoleAttribute)==kAXMenuItemRole && t($0,kAXTitleAttribute)=="Reset to Default"})else{throw Failure(reason:"Exact reset choice missing")}
            try clickElement(reset)
            try wait{find("fugue-shortcut-newTab").map{t($0,kAXValueAttribute)}=="⌘T"}
            report["recipientResetPassed"]=true
            if #available(macOS 15.0,*){try captureSettings("shortcut-recipient-reset")}
        }else{
            guard let menu=find("fugue-shortcuts-configuration")else{throw Failure(reason:"Configuration toolbar missing")}
            try clickElement(menu)
            try wait{all().contains{t($0,kAXRoleAttribute)==kAXMenuItemRole && t($0,kAXTitleAttribute)=="Reset All…"}}
            guard let choice=all().first(where:{t($0,kAXRoleAttribute)==kAXMenuItemRole && t($0,kAXTitleAttribute)=="Reset All…"})else{throw Failure(reason:"Reset All choice missing")}
            try clickElement(choice);try alertButton("Reset All")
            try wait{!all().contains{t($0,kAXRoleAttribute)==kAXSheetRole}}
            report["victimGlobalResetPassed"]=true
        }
        try closeSettings();report["passed"]=true;return
    }
    if ["shortcut-conflict-cancel","shortcut-conflict-confirm","shortcut-reset"].contains(mode) {
        if page() != "Shortcuts"{try click("fugue-settings-page-shortcuts");try wait{page()=="Shortcuts"}}
        if find("fugue-shortcuts-filter").map({t($0,kAXValueAttribute)}) != "New Tab"{try enter("fugue-shortcuts-filter","New Tab")}
        if mode=="shortcut-reset" {
            func resetMenu()throws {
                guard let menu=find("fugue-shortcuts-configuration")else{throw Failure(reason:"Configuration toolbar missing")}
                try clickElement(menu)
                try wait{all().contains{t($0,kAXRoleAttribute)==kAXMenuItemRole && t($0,kAXTitleAttribute)=="Reset All…"}}
                guard let choice=all().first(where:{t($0,kAXRoleAttribute)==kAXMenuItemRole && t($0,kAXTitleAttribute)=="Reset All…"})else{throw Failure(reason:"Reset menu missing")}
                try clickElement(choice)
                try wait{all().contains{t($0,kAXRoleAttribute)==kAXSheetRole}}
            }
            try resetMenu();try alertButton("Cancel")
            try wait{!all().contains{t($0,kAXRoleAttribute)==kAXSheetRole}}
            guard find("fugue-shortcut-newTab").map({t($0,kAXValueAttribute)})=="⌘D"else{throw Failure(reason:"Cancelling reset changed binding")}
            report["resetCancelPassed"]=true
            try resetMenu();if #available(macOS 15.0,*){try captureSettings("shortcut-reset-confirmation")}
            try alertButton("Reset All")
            try wait{!all().contains{t($0,kAXRoleAttribute)==kAXSheetRole} && find("fugue-shortcut-newTab").map{t($0,kAXValueAttribute)}=="⌘T"}
            report["resetAllPassed"]=true;try closeSettings()
        }else{
            try click("fugue-shortcut-newTab")
            try wait{find("fugue-shortcut-recorder") != nil}
            try wait{guard let e=find("fugue-shortcut-recorder"),let f=v(ax,kAXFocusedUIElementAttribute)else{return false};return CFEqual(e,f)}
            try key(2,[.maskCommand])
            try wait{all().contains{t($0,kAXRoleAttribute)==kAXSheetRole}}
            let text=all().filter{t($0,kAXRoleAttribute)==kAXStaticTextRole}.map{t($0,kAXValueAttribute)}.joined(separator:"\n")
            guard text.contains("Use it for New Tab instead?"),text.contains("from Default.")else{throw Failure(reason:"Conflict description missing")}
            report["conflictSheetPassed"]=true
            if mode=="shortcut-conflict-cancel" {
                if #available(macOS 15.0,*){try captureSettings("shortcut-conflict")}
                try alertButton("Cancel")
                try wait{!all().contains{t($0,kAXRoleAttribute)==kAXSheetRole} && find("fugue-shortcut-newTab").map{t($0,kAXValueAttribute)}=="⌘T"}
                report["cancelPreservedBinding"]=true
            }else{
                try alertButton("Use for New Tab")
                try wait{!all().contains{t($0,kAXRoleAttribute)==kAXSheetRole} && find("fugue-shortcut-newTab").map{t($0,kAXValueAttribute)}=="⌘D"}
                report["confirmedBinding"]=true;try closeSettings()
            }
        }
        report["passed"]=true;return
    }
    if mode=="shortcuts" {
        func editing()throws {
            try wait{find("fugue-shortcut-recorder") != nil}
            guard !all().contains(where:{t($0,kAXRoleAttribute)==kAXSheetRole})else{throw Failure(reason:"Recorder opened a sheet")}
            try wait{guard let e=find("fugue-shortcut-recorder"),let f=v(ax,kAXFocusedUIElementAttribute)else{return false};return CFEqual(e,f)}
        }
        func bound(_ id:String,_ label:String)->Bool {find(id).map{t($0,kAXValueAttribute)==label} ?? false}
        try click("fugue-settings-page-shortcuts");try wait{page()=="Shortcuts"}
        try enter("fugue-shortcuts-filter","New Tab")
        try click("fugue-shortcut-newTab");try editing()
        if #available(macOS 15.0,*){try captureSettings("inline-recording")}
        try click("fugue-shortcut-remove")
        try wait{find("fugue-shortcut-recorder")==nil && bound("fugue-shortcut-newTab","")}
        report["removedLastBinding"]=true
        try click("fugue-shortcut-newTab");try editing()
        try click("fugue-shortcut-cancel")
        try wait{find("fugue-shortcut-recorder")==nil && bound("fugue-shortcut-newTab","")}
        report["cancelledEmptyRecording"]=true
        try click("fugue-shortcut-newTab");try editing()
        try key(16,[.maskCommand])
        try wait{find("fugue-shortcut-recorder")==nil && bound("fugue-shortcut-newTab","⌘Y")}
        report["inlineAutosave"]=true
        try click("fugue-shortcut-newTab");try editing();try key(53)
        try wait{find("fugue-shortcut-recorder")==nil && bound("fugue-shortcut-newTab","⌘Y")}
        report["escapePreservedBinding"]=true
        // The source reveals Add only while the row is hovered or recording.
        try click("fugue-shortcut-newTab");try editing()
        try click("fugue-shortcut-add-newTab");try editing();try key(32,[.maskCommand])
        try wait{find("fugue-shortcut-recorder")==nil && bound("fugue-shortcut-newTab-1","⌘U")}
        guard bound("fugue-shortcut-newTab","⌘Y")else{throw Failure(reason:"Adding replaced the primary binding")}
        report["addedBinding"]=true
        try click("fugue-shortcut-newTab-1");try editing();try key(34,[.maskCommand])
        try wait{find("fugue-shortcut-recorder")==nil && bound("fugue-shortcut-newTab-1","⌘I")}
        guard bound("fugue-shortcut-newTab","⌘Y")else{throw Failure(reason:"Editing alternate replaced the primary binding")}
        report["editedAlternateOnly"]=true
        if #available(macOS 15.0,*){try captureSettings("multiple-bindings")}
        try enter("fugue-shortcuts-filter","cmd+i")
        try wait{find("fugue-shortcut-newTab") != nil}
        report["alternateKeySearchPassed"]=true
        try enter("fugue-shortcuts-filter","cmd+y")
        try wait{find("fugue-shortcut-newTab") != nil}
        report["shortcutRecorded"]=true;report["keySearchPassed"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="gestures" {
        try click("fugue-settings-page-interface");try wait{page()=="Interface"}
        let before=find("fugue-trackpad-gestures").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue
        guard let before else{throw Failure(reason:"Gesture switch missing")}
        try click("fugue-trackpad-gestures")
        try wait{find("fugue-trackpad-gestures").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue == !before}
        report["gesturesEnabled"] = !before
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="tab-icon-colors" {
        try click("fugue-settings-page-interface");try wait{page()=="Interface"}
        try choose("fugue-tab-icon-colors","For active panes")
        report["conditionalColorSelected"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="tab-icons" {
        try click("fugue-settings-page-interface");try wait{page()=="Interface"}
        try click("fugue-tab-icon-count",fraction:0)
        try wait{find("fugue-tab-icon-count").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.intValue==0}
        report["hiddenCountPassed"]=true
        try click("fugue-tab-icon-count",fraction:1)
        try wait{find("fugue-tab-icon-count").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.intValue==5}
        for title in ["Never","For active tabs","Always","For active panes"] {try choose("fugue-tab-icon-colors",title)}
        report["countAndColorControlsPassed"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="session" {
        guard CommandLine.arguments.count>4 else{throw Failure(reason:"Missing owned startup command")}
        try click("fugue-settings-page-terminal");try wait{page()=="Terminal"}
        try click("fugue-prefer-generated-titles")
        try wait{find("fugue-prefer-generated-titles").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==false}
        try enter("fugue-startup-command",CommandLine.arguments[4])
        report["sessionControlsPassed"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="text-colors" {
        try click("fugue-settings-page-terminal");try wait{page()=="Terminal"}
        if find("fugue-improve-contrast").flatMap({v($0,kAXValueAttribute)as?NSNumber})?.boolValue==false {
            try click("fugue-improve-contrast")
            try wait{find("fugue-improve-contrast").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==true}
        }
        try click("fugue-improve-contrast")
        try wait{find("fugue-improve-contrast").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==false}
        try click("fugue-force-theme-palette")
        try wait{find("fugue-improve-contrast").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==true && find("fugue-improve-contrast").flatMap{v($0,kAXEnabledAttribute)as?NSNumber}?.boolValue==false}
        try click("fugue-display-p3")
        try wait{find("fugue-display-p3").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==true}
        report["textColorControlsPassed"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="selection-colors" {
        try click("fugue-settings-page-terminal");try wait{page()=="Terminal"}
        try choose("fugue-selection-foreground","Cell Background")
        try choose("fugue-selection-background","Cell Foreground")
        report["selectionColorControlsPassed"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="padding" {
        try click("fugue-settings-page-terminal");try wait{page()=="Terminal"}
        try choose("fugue-padding-color","Background")
        try choose("fugue-padding-color","Extend Always")
        report["paddingControlsPassed"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="input" {
        try click("fugue-settings-page-terminal");try wait{page()=="Terminal"}
        try choose("fugue-option-key","Sends Alt")
        try click("fugue-smooth-scrolling")
        try wait{find("fugue-smooth-scrolling").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==true}
        report["inputControlsPassed"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="behavior" {
        try click("fugue-settings-page-terminal");try wait{page()=="Terminal"}
        try choose("fugue-cursor-style","Bar")
        try choose("fugue-cursor-blink-speed","Custom")
        try enter("fugue-cursor-blink-interval","725")
        try click("fugue-cursor-force-style")
        try wait{find("fugue-cursor-force-style").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==true}
        try choose("fugue-application-link-policy","Never Open")
        report["cursorAndLinkControlsPassed"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="local" {
        try click("fugue-settings-page-interface");try wait{page()=="Interface"}
        for (id,expected) in [("fugue-fill-tab-space",true),("fugue-match-program-backgrounds",false)] {
            try click(id)
            try wait{find(id).flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==expected}
        }
        try click("fugue-settings-page-terminal");try wait{page()=="Terminal"}
        try click("fugue-show-recent-paths")
        try wait{find("fugue-show-recent-paths").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==false}
        report["localTogglesPassed"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    if mode=="selection" {
        try click("fugue-settings-page-terminal");try wait{page()=="Terminal"}
        try click("fugue-copy-on-selection")
        try wait{find("fugue-copy-on-selection").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==true}
        try click("fugue-selection-rounded-corners")
        try wait{find("fugue-selection-rounded-corners").flatMap{v($0,kAXValueAttribute)as?NSNumber}?.boolValue==false}
        report["selectionTogglesPassed"]=true
        guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Settings Close missing")}
        try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Settings Close failed")}
        report["passed"]=true;return
    }
    var scenes:[[String:Any]]=[]
    for name in ["interface","themes","terminal"] {
        try click("fugue-settings-page-"+name);try wait{page()==name.capitalized}
        let required=name=="interface" ? "fugue-interface-tint":name=="themes" ? "fugue-theme-new-light":"fugue-font-choose"
        try wait{find(required) != nil}
        var scene:[String:Any]=["page":name,"requiredControl":required]
        if #available(macOS 15.0,*),CGPreflightScreenCaptureAccess(){
            var content:SCShareableContent?,error:Error?,ready=false
            SCShareableContent.getExcludingDesktopWindows(false,onScreenWindowsOnly:true){c,e in content=c;error=e;ready=true};try wait{ready};if let error{throw error}
            guard let window=content?.windows.first(where:{$0.owningApplication?.processID==pid&&abs($0.frame.minX-bounds.minX)<1&&abs($0.frame.minY-bounds.minY)<1&&abs($0.frame.width-bounds.width)<1})else{throw Failure(reason:"Owned Settings capture target unavailable")}
            let cfg=SCStreamConfiguration();cfg.width=1480;cfg.height=1144;cfg.includeChildWindows=false;cfg.ignoreShadowsSingleWindow=true;cfg.showsCursor=false;cfg.colorSpaceName=CGColorSpace.sRGB
            var image:CGImage?;ready=false;SCScreenshotManager.captureImage(contentFilter:SCContentFilter(desktopIndependentWindow:window),configuration:cfg){i,e in image=i;error=e;ready=true};try wait{ready};try admitted();if let error{throw error}
            guard let image,let bytes=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])else{throw Failure(reason:"Settings screenshot unavailable")}
            let file=output.deletingLastPathComponent().appendingPathComponent("settings-"+name+".png");try bytes.write(to:file);scene["screenshot"]=file.path
        }
        scenes.append(scene)
    }
    report["scenes"]=scenes
    func history(_ label:String)throws{
        guard let button=all().first(where:{[t($0,kAXDescriptionAttribute),t($0,kAXTitleAttribute),t($0,kAXHelpAttribute)].contains(label) && (v($0,kAXEnabledAttribute)as?NSNumber)?.boolValue==true})else{throw Failure(reason:"History button missing: "+label)}
        try admitted();guard AXUIElementPerformAction(button,kAXPressAction as CFString) == .success else{throw Failure(reason:"History action failed")}
    }
    try history("Back");try wait{page()=="Themes"}
    try history("Forward");try wait{page()=="Terminal"}
    report["historyPassed"]=true
    try enter("fugue-settings-search","font spacing");try wait{find("fugue-settings-result-typography") != nil}
    try click("fugue-settings-result-typography");try wait{page()=="Terminal" && find("fugue-font-choose") != nil && find("fugue-settings-search").map{t($0,kAXValueAttribute)}=="font spacing"}
    report["searchRoutePassed"]=true
    try click("fugue-settings-page-interface")
    let tint=try reveal("fugue-interface-tint"),before=(v(tint,kAXValueAttribute)as?NSNumber)?.boolValue
    try click("fugue-interface-tint");try wait{(v(tint,kAXValueAttribute)as?NSNumber)?.boolValue != before}
    try click("fugue-interface-tint");try wait{(v(tint,kAXValueAttribute)as?NSNumber)?.boolValue == before}
    report["liveBindingRestored"]=true
    guard let close=v(settings,kAXCloseButtonAttribute)else{throw Failure(reason:"Owned settings close missing")}
    try admitted();guard AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Owned settings close failed")}
    report["passed"]=true;print(output.path)
}
do{try run()}catch{print(error);exit(1)}
