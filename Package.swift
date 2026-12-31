// swift-tools-version: 6.0
import PackageDescription
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let ghostty = root + "/.cache/ghostty-vt"

// Files every client reads live in shared/, outside the targets: each target that uses them has a
// link there (Sources/Fugue/Shared, Sources/FugueDeck/Shared, Sources/CLua). The resource bundles
// keep the folders under these names.
let sharedResources = ["ShellIntegration", "Localization", "ProgramGlyphs", "SymbolFonts", "Themes", "InterfaceMaterials",
                       "SettingsArt", "ActivitySounds", "AgentIntegration", "LuaConfig", "Help", "Tables", "WebTerminalAssets"]

let package = Package(
    name: "Fugue",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Fugue", targets: ["Fugue"]),
               .executable(name: "FugueCLI", targets: ["FugueCLI"]),
               .executable(name: "FugueDeck", targets: ["FugueDeck"]),
               .executable(name: "FugueDeckLauncher", targets: ["FugueDeckLauncher"]),
               .executable(name: "FuguePTYLauncher", targets: ["FuguePTYLauncher"]),
               .library(name: "FugueServerMenu", type: .dynamic, targets: ["FugueServerMenu"]),
               .executable(name: "FugueServerHelper", targets: ["FugueServerHelper"]),
               .executable(name: "FugueUpdater", targets: ["FugueUpdater"])],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle.git", from: "2.6.0"),
    ],
    targets: [
        .executableTarget(name: "FuguePTYLauncher", path: "Sources/PTYLauncher",
                          linkerSettings: [.linkedLibrary("util")]),
        // "Fugue Agents.app" in Applications: opens the Fugue Agents embedded in Fugue.app (scripts/build.sh).
        .executableTarget(name: "FugueDeckLauncher", path: "Sources/FugueDeckLauncher",
                          swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        .target(name:"CDebugSupport",path:"Sources/CDebugSupport",publicHeadersPath:"include",
                cSettings:[.define("FUGUE_DEBUG_SUPPORT",.when(configuration:.debug))]),
        .target(name: "CSQLiteSupport", path: "Sources/CSQLiteSupport", publicHeadersPath: "include",
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name:"CLua",path:"Sources/CLua",exclude:["LICENSE","provenance.json"],publicHeadersPath:"include",
                cSettings:[.headerSearchPath("vendor"),.define("LUA_USE_POSIX"),.unsafeFlags(["-Os"],.when(configuration:.release))],linkerSettings:[.linkedLibrary("m")]),
        .target(name: "CTerminal", path: "Sources/CTerminal", publicHeadersPath: "include",
                cSettings: [.unsafeFlags(["-I" + ghostty + "/include"]), .unsafeFlags(["-Os"], .when(configuration: .release))],
                linkerSettings: [.unsafeFlags([ghostty + "/lib/libghostty-vt.a"]),
                                 .linkedFramework("CoreGraphics"), .linkedFramework("ImageIO")]),
        .target(name: "FugueConfigurationValue", path: "Sources/FugueConfigurationValue",
                swiftSettings: [.swiftLanguageMode(.v6), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        .target(name: "FugueFoundation", dependencies: ["FugueConfigurationValue", "CSQLiteSupport"], path: "Sources/FugueFoundation",
                swiftSettings: [.swiftLanguageMode(.v6), .unsafeFlags(["-Osize"], .when(configuration: .release))],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "FugueControlProtocol", dependencies: ["FugueConfigurationValue"], path: "Sources/FugueControlProtocol",
                swiftSettings: [.swiftLanguageMode(.v6), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        // How fugue-server's replies and events are read without parsing them whole, shared by
        // Fugue and Fugue Agents.
        .target(name: "FugueRPCWire", path: "Sources/FugueRPCWire",
                swiftSettings: [.swiftLanguageMode(.v6), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        .target(name: "FugueCodingAgents", dependencies: ["FugueFoundation", "CTerminal"], path: "Sources/FugueCodingAgents",
                swiftSettings: [.swiftLanguageMode(.v6), .unsafeFlags(["-Osize"], .when(configuration: .release))],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        // How a terminal's status records read as background work (waiting on subagents, work
        // left running after the turn), shared by Fugue and Fugue Agents so both apps agree.
        .target(name: "FugueStatusGlyphs", path: "Sources/FugueStatusGlyphs",
                swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        .executableTarget(name: "FugueCLI", dependencies: ["FugueControlProtocol"], path: "Sources/FugueCLI",
                          swiftSettings: [.swiftLanguageMode(.v6), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        .executableTarget(name: "Fugue", dependencies: ["FugueConfigurationValue", "FugueFoundation", "FugueControlProtocol", "FugueCodingAgents", "FugueStatusGlyphs", "FugueRPCWire", "FugueSettingsUI", "FugueServerSettingsKit", "FugueUpdateKit", "CTerminal", "CDebugSupport", "CLua", .product(name: "Sparkle", package: "Sparkle")], path: "Sources/Fugue",
                          resources: sharedResources.map { .copy("Shared/" + $0) } + [.copy("AppIcons")],
                          swiftSettings: [.swiftLanguageMode(.v5)],
                          linkerSettings: [.linkedLibrary("sqlite3")]),
        // The look and navigation of every Fugue Settings window (the Terminal's Settings, Deck's
        // Settings, the menu bar helper's Server Settings): window chrome, sidebar, search, cards,
        // rows and controls, so the three cannot drift apart.
        .target(name: "FugueSettingsUI", path: "Sources/FugueSettingsUI",
                swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        // The server-level settings (remote hosts, relay, Web Shell, Feishu, scheduled tasks, agent
        // integrations, the server itself) as SwiftUI views that talk only to fugue-server: shown
        // by Fugue Agents and by the "Fugue Server" menu bar helper.
        .target(name: "FugueServerSettingsKit", dependencies: ["FugueSettingsUI"], path: "Sources/FugueServerSettingsKit",
                swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        // "Fugue Server.app" (Fugue.app/Contents/Helpers): the server's menu bar icon, start/stop/
        // restart and its Server Settings window (scripts/build.sh).
        .executableTarget(name: "FugueServerHelper", dependencies: ["FugueServerMenu"], path: "Sources/FugueServerHelperEntry",
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .target(name: "FugueServerMenu", dependencies: ["FugueSettingsUI", "FugueServerSettingsKit", "FugueUpdateKit"], path: "Sources/FugueServerHelper",
                          swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        // What the Terminal app's updater and the headless updater (run while the Terminal app is
        // closed) agree on: the update settings and how the feed is derived from them, the headless
        // updater's decisions and the line it reports with.
        .target(name: "FugueUpdateKit", path: "Sources/FugueUpdateKit",
                swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        // "FugueUpdater" (Fugue.app/Contents/Helpers): one Sparkle update cycle for the Fugue.app it
        // is given, without any interface. The menu bar helper runs it while the Terminal app, which
        // updates the install itself, is closed (scripts/build.sh).
        .executableTarget(name: "FugueUpdater", dependencies: ["FugueUpdateKit", .product(name: "Sparkle", package: "Sparkle")], path: "Sources/FugueUpdater",
                          swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Osize"], .when(configuration: .release))]),
        .target(name: "FugueTestDefaults", path: "Tests/FugueTestDefaults", swiftSettings: [.swiftLanguageMode(.v6)]),
        .testTarget(name: "FugueServerSettingsKitTests", dependencies: ["FugueServerSettingsKit", "FugueSettingsUI", "FugueUpdateKit", "FugueTestDefaults"], path: "Tests/FugueServerSettingsKitTests",
                    swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "FugueDeck", dependencies: ["FugueStatusGlyphs", "FugueSettingsUI", "FugueServerSettingsKit", "FugueRPCWire"], path: "Sources/FugueDeck",
                          exclude: sharedResources.filter { $0 != "ProgramGlyphs" }.map { "Shared/" + $0 },
                          resources: [.copy("Resources/AgentGlyphs"), .copy("Shared/ProgramGlyphs")],
                          swiftSettings: [.swiftLanguageMode(.v5)],
                          linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "FugueDeckTests", dependencies: ["FugueDeck", "FugueStatusGlyphs", "FugueRPCWire", "FugueSettingsUI", "FugueServerSettingsKit", "FugueTestDefaults"], path: "Tests/FugueDeckTests",
                    swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "FugueTests", dependencies: ["FugueConfigurationValue", "FugueFoundation", "FugueControlProtocol", "FugueCodingAgents", "FugueStatusGlyphs", "FugueRPCWire", "CTerminal", "Fugue", "FugueSettingsUI", "FugueServerSettingsKit", "FugueTestDefaults"], path: "Tests/FugueTests",
                    resources: [.copy("Fixtures")],
                    swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
