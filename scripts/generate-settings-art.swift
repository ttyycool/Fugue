import AppKit
import CryptoKit

guard CommandLine.arguments.count==3,let bundle=Bundle(path:CommandLine.arguments[1])else{fatalError("Usage: swift scripts/generate-settings-art.swift <reference.app> <output-directory>")}
let output=URL(fileURLWithPath:CommandLine.arguments[2])
try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
let names=["InterfaceChoice","InterfaceTrafficLights","SettingsIconInterface","SettingsIconThemes","SettingsIconTerminal","SettingsIconShortcuts","SettingsIconNotifications","SettingsIconNotiProgress","SettingsIconNotiBlocked","SettingsIconNotiError","SettingsIconNotiDone","SettingsIconIntegrations","SettingsIconDeveloper"]
var records:[[String:Any]]=[]
func sha(_ data:Data)->String{SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()}
for name in names {
    for (scheme,appearance)in [("light",NSAppearance.Name.aqua),("dark",.darkAqua)] {
        var bytes:Data?
        NSAppearance(named:appearance)!.performAsCurrentDrawingAppearance {
            guard let image=bundle.image(forResource:NSImage.Name(name))else{return}
            var rect=NSRect(origin:.zero,size:NSSize(width:image.size.width*2,height:image.size.height*2))
            if let cg=image.cgImage(forProposedRect:&rect,context:nil,hints:nil){bytes=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:])}
        }
        guard let bytes else{fatalError("Missing source setting image: "+name)}
        let file=name+"-"+scheme+".png";try bytes.write(to:output.appendingPathComponent(file))
        records.append(["name":name,"appearance":scheme,"file":file,"sha256":sha(bytes)])
    }
}
let source=bundle.bundleURL.appendingPathComponent("Contents/Resources/Assets.car")
let record:[String:Any]=["format":"fugue-settings-art-v1","referenceBuild":bundle.object(forInfoDictionaryKey:"CFBundleVersion")as?String ?? "unknown","sourceAssetsSHA256":sha(try Data(contentsOf:source)),"images":records]
try JSONSerialization.data(withJSONObject:record,options:[.prettyPrinted,.sortedKeys]).write(to:output.appendingPathComponent("provenance.json"))
print("Exported",records.count,"appearance-specific settings images")
