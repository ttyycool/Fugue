---
name: fugue-ci-sdk-compat
description: Maintain source and packaging compatibility with Fugue's release toolchain (macOS 15, Xcode 16.1, Swift 6.0.2, macOS 15.1 SDK) while still enabling macOS 15.2+ and macOS 26+ features at runtime. Use whenever adding or editing #available(macOS 15.2+) / #available(macOS 26+) code, new AppKit or SwiftUI APIs (e.g. NSGlassEffectView, Writing Tools, glassEffect), Swift 6.1+/6.2+ syntax, or release scripts (scripts/build.sh, scripts/make-dmg.sh, scripts/dmg-background.swift).
---

# Fugue CI & SDK Compatibility (Xcode 16.1 / macOS 15.1 SDK)

## Why this rule exists

Developer machines usually build Fugue with **Xcode 26+ / Swift 6.2+ / macOS 26 SDK**, while
shipping releases are built with **macOS 15 + Xcode 16.1 / Swift 6.0.2 / macOS 15.1 SDK**.

`if #available(macOS 15.2, *)` and `if #available(macOS 26.0, *)` only check the **runtime OS**.
They do **not** stop the Xcode 16.1 compiler from type-checking symbols that did not exist in the
macOS 15.1 SDK, which causes release builds to fail even when local builds pass.

## Swift source rules (`apps/macos/Sources/` and `apps/macos/Tests/`)

### 1. Gate every macOS 15.2+ and macOS 26.0+ SDK symbol at compile time

- **macOS 15.2+ APIs** (for example `NSMenu.automaticallyInsertsWritingToolsItems`):
  guard direct typed access with `#if compiler(>=6.1)`.
- **macOS 26.0+ APIs** (for example `NSGlassEffectView`, SwiftUI `.glassEffect`):
  guard direct typed access with `#if compiler(>=6.2)`.
- **Swift 6.1+ / 6.2+ language features** (for example `InlineArray`, `Span`, newer standard library APIs):
  do not use unguarded in `apps/macos/Sources/` or `apps/macos/Tests/`; `apps/macos/Package.swift` targets `swift-tools-version: 6.0`
  and `macOS 14.0`.

### 2. Preserve runtime behavior via Objective-C bridging in `#else`

Because release DMGs are compiled on Xcode 16.1 and run on users' macOS 15.2+ / macOS 26 Macs,
do **not** silently drop features in `#else` when AppKit exposes them dynamically at runtime.
Follow the two established patterns in this repo:

1. **New property on an existing AppKit class** (see `NSMenu.disableWritingToolsItemsIfAvailable()`
   in `apps/macos/Sources/Terminal/TerminalView.swift`):
   - In `#if compiler(>=6.1)`: set the typed property directly.
   - In `#else`: call an `internal` dynamic helper that checks `responds(to: NSSelectorFromString(...))`
     and applies KVC (`setValue(_:forKey:)`).
2. **New AppKit view/class** (see `LiquidGlassSupport` in `apps/macos/Sources/Terminal/WorkspaceMaterials.swift`):
   - Resolve the class via `NSClassFromString("NSGlassEffectView") as? NSView.Type`.
   - Instantiate with `glassClass.init(frame: .zero)`, verify each selector with `responds(to:)`,
     and pass explicit `NSNumber` wrappers for scalar KVC values (`Int` enum raw values, `CGFloat`).
   - Check `isAvailable` alongside `#available(macOS 26.0, *)` and fall back cleanly (e.g.
     `NSVisualEffectView`) if the class is absent on macOS 14/15.
   - Keep pure type checks (such as `isGlassEffectView(_:)`) nonisolated so synchronous tests and
     callers do not trigger Swift 6 `@MainActor` isolation errors.

### 3. Keep `apps/macos/Tests/` SDK-compatible and test the dynamic bridge unconditionally

- Never leave bare macOS 15.2+ / 26.0+ SDK symbols in `apps/macos/Tests/FugueTests/` without either calling a
  compatible helper or guarding with `#if compiler(...)`.
- Define the dynamic ObjC helpers (`disableWritingToolsItemsDynamically`, `makeDynamicView`,
  `setDynamicTintColor`, `setDynamicCornerRadius`) **outside** `#else` so they are always compiled
  on developer machines, and add unit tests that invoke them directly against real macOS 15.2+ / 26+
  AppKit classes (see `ContextMenuTests.testDynamicWritingToolsDisableHelperWorksOnMacOS15_2AndLater`
  and `MaterialRecipeTests.testDynamicLiquidGlassBridgeConfiguresNativeGlassViewOnMacOS26`).

## Release & packaging script rules

- **AppIcon `.icon` fallback**: Xcode 16.1's `actool` does not understand Xcode 26 Icon Composer
  `apps/macos/Resources/AppIcon.icon` and exits `0` without writing `Assets.car` or `AppIcon.icns`. Keep
  `scripts/build.sh`'s existence check (`[ -f "$icon_work/Assets.car" ] && [ -f "$icon_work/AppIcon.icns" ]`)
  and fallback to `apps/macos/Resources/AppIcon.icns`, and keep `CFBundleIconFile = AppIcon` in `apps/macos/Resources/Info.plist`.
- **Helper Swift scripts**: `scripts/dmg-background.swift` and inline `swift -e` snippets in
  `scripts/build.sh` run on the release machine's Swift 6.0.2; stick to macOS 14 / Swift 6.0 APIs.
- **Codesign hygiene**: `scripts/build.sh` must strip `.DS_Store` from `Contents/Resources`,
  re-sign Sparkle inner helpers (`Autoupdate`, `Updater.app`, `Sparkle.framework`) before sealing
  `dist/Fugue.app`, and validate with `codesign --verify --deep --strict`.
- **Notarization ordering**: sign the update feed (Sparkle appcast) **after** notarization and
  stapling, because stapling appends bytes and invalidates any earlier Ed25519 signature and
  enclosure `length`.

## Pre-push / pre-release audit

Before pushing changes that touch AppKit/SwiftUI availability, platform visuals, or release scripts,
scan `apps/macos/Sources/` and `apps/macos/Tests/` for unguarded newer-SDK references:

```sh
git grep -n -E "#available\(macOS (15\.[2-9]|26)|@available\(macOS (15\.[2-9]|26)|NSGlassEffectView|glassEffect|automaticallyInsertsWritingToolsItems|WritingTools" -- apps/macos/Sources/ apps/macos/Tests/
```

Every hit must either go through a `#if compiler(...)`-guarded helper (with runtime fallback where
appropriate) or reside inside a `#if compiler(...)` block itself.
