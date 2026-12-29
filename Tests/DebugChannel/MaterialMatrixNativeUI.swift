import AppKit
import ApplicationServices
import ScreenCaptureKit
_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)
struct Failure:Error{let reason:String}
func v(_ e:AXUIElement,_ n:String)->CFTypeRef?{var out:CFTypeRef?;return AXUIElementCopyAttributeValue(e,n as CFString,&out) == .success ? out:nil}
func t(_ e:AXUIElement,_ n:String)->String{v(e,n)as?String ?? ""}
func nodes(_ root:AXUIElement)->[AXUIElement]{var out:[AXUIElement]=[];func walk(_ e:AXUIElement,_ depth:Int){guard depth<20,out.count<3000 else{return};out.append(e);if t(e,kAXRoleAttribute) != kAXTextAreaRole{(v(e,kAXChildrenAttribute)as?[AXUIElement] ?? []).forEach{walk($0,depth+1)}}};walk(root,0);return out}
func axFrame(_ e:AXUIElement)->CGRect?{
 guard let a=v(e,kAXPositionAttribute),let b=v(e,kAXSizeAttribute),CFGetTypeID(a)==AXValueGetTypeID(),CFGetTypeID(b)==AXValueGetTypeID()else{return nil}
 var point=CGPoint.zero,size=CGSize.zero
 guard AXValueGetValue(unsafeBitCast(a,to:AXValue.self),.cgPoint,&point),AXValueGetValue(unsafeBitCast(b,to:AXValue.self),.cgSize,&size)else{return nil}
 return CGRect(origin:point,size:size)
}
func run()throws{
 guard CommandLine.arguments.count==5,let pid=Int32(CommandLine.arguments[1]),let id=UInt32(CommandLine.arguments[2]),let app=NSRunningApplication(processIdentifier:pid),app.bundleIdentifier=="local.fugue.debug",app.bundleURL?.resolvingSymlinksInPath().path==FileManager.default.currentDirectoryPath+"/.cache/debug/FugueDebug.app",AXIsProcessTrusted(),CGPreflightScreenCaptureAccess()else{throw Failure(reason:"Explicit debug app required")}
 func admitted()throws{let d=CGSessionCopyCurrentDictionary()as?[String:Any];guard d != nil,d?["CGSSessionScreenIsLocked"]as?Bool != true,NSWorkspace.shared.frontmostApplication?.processIdentifier==pid else{throw Failure(reason:"Owned matrix foreground lost")}}
 func wait(_ test:()->Bool)throws{let end=Date().addingTimeInterval(4);while !test(){try admitted();if Date()>end{throw Failure(reason:"Owned matrix deadline")};RunLoop.current.run(until:Date().addingTimeInterval(0.02))}}
 let output=URL(fileURLWithPath:CommandLine.arguments[3]),mode=CommandLine.arguments[4]
 try admitted()
 if mode=="place-main" {
  let ax=AXUIElementCreateApplication(pid),windows=v(ax,kAXWindowsAttribute)as?[AXUIElement] ?? []
  guard let owned=windows.first(where:{(v($0,kAXMainAttribute)as?NSNumber)?.boolValue==true}),let current=axFrame(owned)else{throw Failure(reason:"Owned main AX window missing")}
  let display=CGDisplayBounds(CGMainDisplayID())
  var point=CGPoint(x:display.minX+max(20,(display.width-current.width)/2),y:display.minY+max(40,(display.height-current.height)/2))
  guard AXUIElementSetAttributeValue(owned,kAXPositionAttribute as CFString,AXValueCreate(.cgPoint,&point)!) == .success else{throw Failure(reason:"Owned window placement failed")}
  RunLoop.current.run(until:Date().addingTimeInterval(0.2));try admitted()
  return
 }
 if mode=="restore-cursor" {
  guard let value=try JSONSerialization.jsonObject(with:Data(contentsOf:output))as?[String:Double],let x=value["originalX"],let y=value["originalY"],let tx=value["targetX"],let ty=value["targetY"],[x,y,tx,ty].allSatisfy(\.isFinite)else{throw Failure(reason:"Invalid owned cursor record")}
  guard let current=CGEvent(source:nil)?.location else{throw Failure(reason:"Cursor unavailable")}
  // A user move cancels restoration. Never drag or click an unrelated surface.
  if !CGEventSource.buttonState(.combinedSessionState,button:.left),!CGEventSource.buttonState(.combinedSessionState,button:.right),!CGEventSource.buttonState(.combinedSessionState,button:.center),hypot(current.x-tx,current.y-ty)<2 {
   let event=CGEvent(mouseEventSource:nil,mouseType:.mouseMoved,mouseCursorPosition:CGPoint(x:x,y:y),mouseButton:.left)!
   event.flags=[];event.post(tap:.cgSessionEventTap)
  }
  return
 }
 if mode=="done"{
  let ax=AXUIElementCreateApplication(pid),windows=v(ax,kAXWindowsAttribute)as?[AXUIElement] ?? []
  guard let settings=windows.first(where:{t($0,kAXIdentifierAttribute)=="fugue-settings-window"}),let close=v(settings,kAXCloseButtonAttribute),AXUIElementPerformAction(unsafeBitCast(close,to:AXUIElement.self),kAXPressAction as CFString) == .success else{throw Failure(reason:"Owned Settings Close failed")}
  try wait{!(v(ax,kAXWindowsAttribute)as?[AXUIElement] ?? []).contains{t($0,kAXIdentifierAttribute)=="fugue-settings-window"}}
  return
 }
 RunLoop.current.run(until:Date().addingTimeInterval(0.22));try admitted()
 var content:SCShareableContent?,error:Error?,finished=false;SCShareableContent.getExcludingDesktopWindows(false,onScreenWindowsOnly:true){c,e in content=c;error=e;finished=true};try wait{finished};if let error{throw error}
 guard let window=content?.windows.first(where:{$0.owningApplication?.processID==pid&&$0.windowID==id})else{throw Failure(reason:"Exact owned CG window missing")}
 if mode=="park-cursor" || mode=="park-cursor-outside" {
  guard !CGEventSource.buttonState(.combinedSessionState,button:.left),!CGEventSource.buttonState(.combinedSessionState,button:.right),!CGEventSource.buttonState(.combinedSessionState,button:.center)else{throw Failure(reason:"User pointer gesture active")}
  guard let original=CGEvent(source:nil)?.location else{throw Failure(reason:"Cursor unavailable")}
  var target=CGPoint(x:window.frame.minX+700,y:window.frame.minY+300)
  if mode=="park-cursor-outside" {
   let candidates=[CGPoint(x:window.frame.minX-60,y:window.frame.midY),CGPoint(x:window.frame.maxX+60,y:window.frame.midY),CGPoint(x:window.frame.midX,y:window.frame.minY-60),CGPoint(x:window.frame.midX,y:window.frame.maxY+60)]
   let displays=content?.displays.map{CGDisplayBounds($0.displayID).insetBy(dx:20,dy:20)} ?? []
   guard let point=candidates.first(where:{p in !window.frame.contains(p) && displays.contains{$0.contains(p)}})else{throw Failure(reason:"No safe outside-window cursor point")}
   target=point
  } else {
   var hit:AXUIElement?,owner:Int32=0
   guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(target.x),Float(target.y),&hit) == .success,let hit else{throw Failure(reason:"Owned cursor target missing")}
   AXUIElementGetPid(hit,&owner);guard owner==pid else{
    let windows=v(AXUIElementCreateApplication(pid),kAXWindowsAttribute)as?[AXUIElement] ?? []
    print("Owned cursor diagnostic: SCK=\(window.frame), target=\(target), hitPID=\(owner), ownAX=\(windows.compactMap(axFrame))")
    throw Failure(reason:"Cursor target is not the leased app")
   }
  }
  try JSONSerialization.data(withJSONObject:["originalX":original.x,"originalY":original.y,"targetX":target.x,"targetY":target.y]).write(to:output)
  let event=CGEvent(mouseEventSource:nil,mouseType:.mouseMoved,mouseCursorPosition:target,mouseButton:.left)!
  event.flags=[];event.post(tap:.cgSessionEventTap)
  return
 }
 let config=SCStreamConfiguration();config.width=Int(window.frame.width*2);config.height=Int(window.frame.height*2);config.showsCursor=false;config.ignoreShadowsSingleWindow=true;config.colorSpaceName=CGColorSpace.sRGB
 var image:CGImage?;finished=false;SCScreenshotManager.captureImage(contentFilter:SCContentFilter(desktopIndependentWindow:window),configuration:config){i,e in image=i;error=e;finished=true};try wait{finished};try admitted();if let error{throw error}
 guard let image,let png=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])else{throw Failure(reason:"No owned image")};try png.write(to:output)
}
if #available(macOS 15.0,*){do{try run()}catch{print(error);exit(1)}}
