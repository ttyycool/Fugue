import AppKit
import ApplicationServices
_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)
struct Failure:Error{let reason:String}
func value(_ e:AXUIElement,_ key:String)->CFTypeRef?{var v:CFTypeRef?;return AXUIElementCopyAttributeValue(e,key as CFString,&v) == .success ? v:nil}
func text(_ e:AXUIElement,_ key:String)->String{value(e,key)as?String ?? ""}
func nodes(_ e:AXUIElement)->[AXUIElement]{var result:[AXUIElement]=[];func visit(_ e:AXUIElement,_ d:Int){guard d<24,result.count<5000 else{return};result.append(e);guard text(e,kAXRoleAttribute) != kAXTextAreaRole else{return};for c in value(e,kAXChildrenAttribute)as?[AXUIElement] ?? []{visit(c,d+1)}};visit(e,0);return result}
func run()throws {
 guard CommandLine.arguments.count==3,let pid=Int32(CommandLine.arguments[1]),let app=NSRunningApplication(processIdentifier:pid),app.bundleIdentifier=="local.fugue.debug",app.bundleURL?.resolvingSymlinksInPath().path==FileManager.default.currentDirectoryPath+"/.cache/debug/FugueDebug.app",AXIsProcessTrusted()else{throw Failure(reason:"Owned debug app required")}
 let ax=AXUIElementCreateApplication(pid),output=URL(fileURLWithPath:CommandLine.arguments[2]);var report:[String:Any]=["passed":false]
 defer{try?JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:output)}
 func admitted()throws{let s=CGSessionCopyCurrentDictionary()as?[String:Any];guard s != nil,s?["CGSSessionScreenIsLocked"]as?Bool != true,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else{throw Failure(reason:"Owned foreground lost")}}
 func rows()->[String]{(value(ax,kAXWindowsAttribute)as?[AXUIElement] ?? []).flatMap(nodes).filter{text($0,kAXRoleAttribute)==kAXButtonRole}.map{text($0,kAXDescriptionAttribute)}}
 try admitted();let end=Date().addingTimeInterval(3)
 while !rows().contains(where:{$0.contains(", Idle")}) || !rows().contains(where:{$0.contains("Waiting for you")}){try admitted();guard Date()<end else{throw Failure(reason:"Per-process activity rows missing")};RunLoop.current.run(until:Date().addingTimeInterval(0.02))}
 report["rows"]=rows().filter{$0.contains(", Idle") || $0.contains("Waiting for you")}
 for down in [true,false]{try admitted();let key=CGEvent(keyboardEventSource:nil,virtualKey:53,keyDown:down)!;key.flags=[];key.post(tap:.cgSessionEventTap)}
 report["passed"]=true
}
do{try run()}catch{print(error);exit(1)}
