import AppKit
import ApplicationServices
_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)
struct Failure:Error{let reason:String}
func value(_ e:AXUIElement,_ key:String)->CFTypeRef?{var v:CFTypeRef?;return AXUIElementCopyAttributeValue(e,key as CFString,&v) == .success ? v:nil}
func text(_ e:AXUIElement,_ key:String)->String{value(e,key)as?String ?? ""}
func nodes(_ e:AXUIElement)->[AXUIElement]{var result:[AXUIElement]=[];func walk(_ e:AXUIElement,_ d:Int){guard d<25,result.count<6000 else{return};result.append(e);guard text(e,kAXRoleAttribute) != kAXTextAreaRole else{return};for c in value(e,kAXChildrenAttribute)as?[AXUIElement] ?? []{walk(c,d+1)}};walk(e,0);return result}
func run()throws {
    guard (CommandLine.arguments.count==4 || CommandLine.arguments.count==5),let pid=Int32(CommandLine.arguments[1]),let app=NSRunningApplication(processIdentifier:pid),app.bundleIdentifier=="local.fugue.debug",app.bundleURL?.resolvingSymlinksInPath().path==FileManager.default.currentDirectoryPath+"/.cache/debug/FugueDebug.app",AXIsProcessTrusted()else{throw Failure(reason:"Owned debug app required")}
    let output=URL(fileURLWithPath:CommandLine.arguments[2]),mode=CommandLine.arguments[3],ax=AXUIElementCreateApplication(pid)
    var report:[String:Any]=["passed":false,"pid":pid,"mode":mode,"helperEntryUptime":ProcessInfo.processInfo.systemUptime]
    defer{try?JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output)}
    func admitted()throws{let s=CGSessionCopyCurrentDictionary()as?[String:Any];guard s != nil,s?["CGSSessionScreenIsLocked"]as?Bool != true,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else{throw Failure(reason:"Owned foreground lost")}}
    func hint()->AXUIElement?{(value(ax,kAXWindowsAttribute)as?[AXUIElement] ?? []).flatMap(nodes).first{text($0,kAXIdentifierAttribute)=="fugue-key-sequence-indicator"}}
    func wait(_ test:()->Bool)throws{let end=Date().addingTimeInterval(2);while !test(){try admitted();guard Date()<end else{throw Failure(reason:"Hint deadline")};RunLoop.current.run(until:Date().addingTimeInterval(0.01))}}
    do {
        try admitted()
        if CommandLine.arguments.count==5 {
            let trigger=URL(fileURLWithPath:CommandLine.arguments[4])
            guard trigger.deletingLastPathComponent().resolvingSymlinksInPath()==output.deletingLastPathComponent().resolvingSymlinksInPath()else{throw Failure(reason:"Private trigger scope required")}
            // Prime the native AX connection before the three-second prefix
            // lifetime starts; process/AX startup is not user key latency.
            _ = hint()
            try Data().write(to:URL(fileURLWithPath:trigger.path+".ready"))
            let end=Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath:trigger.path){try admitted();guard Date()<end else{throw Failure(reason:"Private trigger deadline")};RunLoop.current.run(until:Date().addingTimeInterval(0.01))}
        }
        if mode=="absent" {RunLoop.current.run(until:Date().addingTimeInterval(0.45));try admitted();guard hint()==nil else{throw Failure(reason:"Retired/disabled hint remained visible")}}
        else {
            try wait{hint() != nil};guard let indicator=hint()else{throw Failure(reason:"Hint missing")}
            let label=text(indicator,kAXDescriptionAttribute)
            report["description"]=label;report["role"]=text(indicator,kAXRoleAttribute)
            guard text(indicator,kAXRoleAttribute)==kAXButtonRole else{throw Failure(reason:"Hint is not the native button")}
            if mode=="expand" {
                guard label=="Waiting for the next key after Control B" else{throw Failure(reason:"Prefix label differs")}
                guard AXUIElementPerformAction(indicator,kAXPressAction as CFString) == .success else{throw Failure(reason:"Show Keys press failed")}
                try wait{hint().map{text($0,kAXValueAttribute)}=="Expanded"}
                RunLoop.current.run(until:Date().addingTimeInterval(0.2));try admitted()
            }else if mode=="nested" {guard label=="Waiting for the next key after Control B, H"else{throw Failure(reason:"Nested label differs")}}
            else if mode=="mode" {guard label=="In navigation mode. Waiting for a key."else{throw Failure(reason:"Mode label differs")}}
            else if mode != "prefix"{throw Failure(reason:"Unknown phase")}
        }
        report["passed"]=true
    }catch{report["error"]=String(describing:error);report["frontmostAfterFailure"]=NSWorkspace.shared.frontmostApplication?.localizedName;report["frontmostPIDAfterFailure"]=NSWorkspace.shared.frontmostApplication?.processIdentifier;throw error}
}
do{try run()}catch{print(error);exit(1)}
