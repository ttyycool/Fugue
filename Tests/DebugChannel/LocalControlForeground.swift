import AppKit
import CoreGraphics
_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)
let args=CommandLine.arguments
var result:[String:Any]=["frontmostPID":NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0]
let session=CGSessionCopyCurrentDictionary()as?[String:Any]
result["locked"]=(session?["CGSSessionScreenIsLocked"]as?Bool ?? false) || session==nil
if args.count>=3,let pid=Int32(args[2]),let app=NSRunningApplication(processIdentifier:pid),app.bundleIdentifier?.hasPrefix("local.fugue.control-qa.")==true,app.bundleURL?.path.hasPrefix("/private/tmp/fugue-qa-control-")==true {
    let ownedForeground=NSWorkspace.shared.frontmostApplication?.processIdentifier==pid
    result["ownedForeground"]=ownedForeground
    if args[1]=="restore",args.count==4,ownedForeground,let previousPID=Int32(args[3]),let previous=NSRunningApplication(processIdentifier:previousPID),previousPID != pid{result["restored"]=previous.activate(options:[])}
}else if args.count>1,args[1]=="inspect"{result["ownedForeground"]=false}
else if args.count>1{fputs("Explicit owned QA clone required\n",stderr);exit(2)}
let data=try JSONSerialization.data(withJSONObject:result,options:[.sortedKeys]);print(String(decoding:data,as:UTF8.self))
