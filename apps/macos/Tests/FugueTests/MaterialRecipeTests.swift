import AppKit
import SwiftUI
import XCTest
@testable import Fugue

private final class MaterialGeometryCanvas:NSView {override var isFlipped:Bool{true}}

final class MaterialRecipeTests:XCTestCase {
    override func setUp(){super.setUp();_ = NSApplication.shared;NSApp.setActivationPolicy(.prohibited)}
    func testHostedWindowUsesObservedVisualMaterialAndPanesUseGlassOnlyWhenEnabled()throws{
        let theme=try XCTUnwrap(WorkspaceThemes.theme("lavender-postcard"))
        var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass
        let window=WorkspaceMaterialView();window.configure(appearance:appearance,role:.window,dark:false,tint:0xf7f4fb,radius:12,theme:theme)
        XCTAssertEqual(window.materialKind,"visualEffect")
        XCTAssertEqual(try XCTUnwrap(window.subviews.compactMap{$0 as?NSVisualEffectView}.first).material,.hudWindow)
        let pane=WorkspaceMaterialView();pane.configure(appearance:appearance,role:.pane,dark:false,tint:0xf7f4fb,radius:10,theme:theme)
        XCTAssertEqual(pane.materialKind,"paint");XCTAssertFalse(pane.subviews.contains{$0 is NSVisualEffectView})
        if #available(macOS 26.0,*){
            XCTAssertFalse(pane.subviews.contains{LiquidGlassSupport.isGlassEffectView($0)});appearance.paneGlass=true
            pane.configure(appearance:appearance,role:.pane,dark:false,tint:0xf7f4fb,radius:10,theme:theme)
            XCTAssertEqual(pane.materialKind,"liquidGlass");XCTAssertTrue(pane.subviews.contains{LiquidGlassSupport.isGlassEffectView($0)})
        }
        appearance.style = .classic;appearance.tintWithTheme=false
        let tab=WorkspaceMaterialView();tab.configure(appearance:appearance,role:.tab,dark:false,tint:0xf7f4fb,radius:15,theme:theme)
        XCTAssertEqual(tab.materialKind,"visualEffect");XCTAssertEqual(try XCTUnwrap(tab.subviews.compactMap{$0 as?NSVisualEffectView}.first).material,.windowBackground)
        XCTAssertNil(pane.hitTest(.zero));XCTAssertNil(window.hitTest(.zero));XCTAssertNil(tab.hitTest(.zero))
    }
    func testSourceLayerInheritanceRetainsRoleBindingAndPaintOpacity()throws{
        let theme=try XCTUnwrap(WorkspaceThemes.theme("lavender-postcard"))
        var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass;appearance.tintWithTheme=false
        let plain=WorkspaceMaterialRecipes.recipe(appearance:appearance,role:.pane,dark:false,active:true,focused:true,paneStyle:.comfortable,theme:theme)
        XCTAssertFalse(plain.liquid);XCTAssertNil(plain.nativeMaterial)
        XCTAssertEqual(plain.fill?.blend,"overlay");XCTAssertEqual(try XCTUnwrap(plain.fill).color.alphaComponent,0.7,accuracy:0.0001)
        let color=try XCTUnwrap(plain.fill?.color.usingColorSpace(.sRGB));XCTAssertEqual(color.redComponent,247.0/255,accuracy:0.005);XCTAssertEqual(color.blueComponent,251.0/255,accuracy:0.005)
        appearance.tintWithTheme=true
        let inactive=WorkspaceMaterialRecipes.recipe(appearance:appearance,role:.window,dark:false,active:false,focused:true,paneStyle:.comfortable,theme:theme)
        XCTAssertEqual(inactive.nativeMaterial,.underWindowBackground);XCTAssertEqual(try XCTUnwrap(inactive.backdrop).color.alphaComponent,0.6,accuracy:0.0001)
        let tab=WorkspaceMaterialRecipes.recipe(appearance:appearance,role:.tab,dark:true,active:true,focused:true,paneStyle:.comfortable,theme:theme)
        XCTAssertTrue(tab.liquid);XCTAssertNil(tab.tint,"Observed dark selected tabs have no glass tint")
    }
    func testCompactPanesDoNotInheritComfortableGlassOrShadows() throws {
        let theme=try XCTUnwrap(WorkspaceThemes.theme("lavender-postcard"))
        var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass
        for dark in [false,true] {
            for active in [false,true] {
                for focused in [false,true] {
                    appearance.paneGlass=false
                    let plain=WorkspaceMaterialRecipes.recipe(appearance:appearance,role:.pane,dark:dark,active:active,focused:focused,paneStyle:.compact,theme:theme)
                    appearance.paneGlass=true
                    let glass=WorkspaceMaterialRecipes.recipe(appearance:appearance,role:.pane,dark:dark,active:active,focused:focused,paneStyle:.compact,theme:theme)
                    XCTAssertFalse(plain.liquid);XCTAssertFalse(glass.liquid)
                    XCTAssertTrue(glass.shadows.isEmpty)
                    if !dark {
                        XCTAssertEqual(plain.fill?.color,glass.fill?.color);XCTAssertEqual(plain.fill?.opacity,glass.fill?.opacity)
                        XCTAssertEqual(plain.backdrop?.color,glass.backdrop?.color)
                    }
                }
            }
        }
        appearance.paneGlass=true
        XCTAssertTrue(WorkspaceMaterialRecipes.recipe(appearance:appearance,role:.pane,dark:false,active:true,focused:true,paneStyle:.comfortable,theme:theme).liquid)
    }
    func testCompactDarkPlainUsesItsOwnSheetAndFocusPaint() throws {
        let theme=try XCTUnwrap(WorkspaceThemes.theme("merino-dark"))
        var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass
        func recipe(_ role:WorkspaceMaterialRole,focused:Bool=true)->WorkspaceMaterialRecipe {
            WorkspaceMaterialRecipes.recipe(appearance:appearance,role:role,dark:true,active:true,focused:focused,paneStyle:.compact,theme:theme)
        }
        XCTAssertNil(recipe(.pane,focused:false).fill)
        XCTAssertEqual(recipe(.pane).fill?.opacity,0.25)
        let plainSheet=recipe(.compactSheet)
        XCTAssertEqual(try XCTUnwrap(plainSheet.backdrop).color.alphaComponent,0.35,accuracy:0.0001)
        XCTAssertNil(plainSheet.nativeMaterial);XCTAssertFalse(plainSheet.liquid)
        let divider=try XCTUnwrap(WorkspaceMaterialRecipes.compactDivider(appearance:appearance,dark:true,active:true,theme:theme))
        XCTAssertEqual(divider.paint.compositingFilter,"overlayBlendMode");XCTAssertEqual(divider.width,1)
        XCTAssertEqual(divider.paint.color.alphaComponent,1,accuracy:0.0001)
        appearance.paneGlass=true
        XCTAssertEqual(try XCTUnwrap(recipe(.pane,focused:false).fill).color.alphaComponent,0.1,accuracy:0.0001)
        XCTAssertEqual(recipe(.pane).fill?.opacity,0.1)
        XCTAssertNil(recipe(.compactSheet).backdrop)
    }
    func testGlassContentFadeUsesSourceWindowAndPaneStateWithoutChangingClassic(){
        var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass
        for dark in [false,true]{
            let faded=PanePresentation(focused:true,windowActive:false,fade:.surfaceAndContent,fadeInactiveWindows:true,dark:dark,interface:appearance)
            XCTAssertEqual(faded.contentOpacity,dark ? 0.8:0.85,accuracy:0.0001)
            let disabled=PanePresentation(focused:true,windowActive:false,fade:.surfaceAndContent,fadeInactiveWindows:false,dark:dark,interface:appearance)
            XCTAssertEqual(disabled.contentOpacity,1)
        }
        appearance.paneGlass=true
        for dark in [false,true]{XCTAssertEqual(PanePresentation(focused:true,windowActive:false,fade:.surfaceAndContent,fadeInactiveWindows:true,dark:dark,interface:appearance).contentOpacity,0.5)}
        appearance.style = .classic
        XCTAssertEqual(PanePresentation(focused:true,windowActive:false,fade:.surfaceAndContent,fadeInactiveWindows:true,interface:appearance).contentOpacity,0.85,"Retained pane-glass preference is inactive in Classic")
        XCTAssertEqual(PanePresentation(focused:true,windowActive:false,fade:.surfaceAndContent,fadeInactiveWindows:true).contentOpacity,0.85)
    }
    func testCompactInactiveGlassPreferenceWithdrawsFocusedContentAndWindowFill() throws {
        var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass
        for dark in [false,true] {
            appearance.paneGlass=false
            let plain=PanePresentation(focused:true,windowActive:false,fade:.surfaceAndContent,fadeInactiveWindows:true,dark:dark,paneStyle:.compact,interface:appearance)
            XCTAssertEqual(plain.contentOpacity,dark ? 0.8:0.85)
            appearance.paneGlass=true
            for focused in [false,true] {
                let pane=PanePresentation(focused:focused,windowActive:false,fade:.surfaceAndContent,fadeInactiveWindows:true,dark:dark,paneStyle:.compact,interface:appearance)
                XCTAssertEqual(pane.contentOpacity,dark ? 0.5:0.6)
            }
        }
        let theme=try XCTUnwrap(WorkspaceThemes.theme("merino-dark"))
        let compact=WorkspaceMaterialRecipes.recipe(appearance:appearance,role:.window,dark:true,active:false,focused:true,paneStyle:.compact,theme:theme)
        XCTAssertNil(compact.fill);XCTAssertNil(compact.backdrop)
        let comfortable=WorkspaceMaterialRecipes.recipe(appearance:appearance,role:.window,dark:true,active:false,focused:true,paneStyle:.comfortable,theme:theme)
        XCTAssertEqual(try XCTUnwrap(comfortable.fill).color.alphaComponent,0.2,accuracy:0.0001)
    }
    func testFloatingGroupsShareGlassWhileChildrenKeepCompactPaintAndContent() throws {
        var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass
        for dark in [false,true] {
            let theme=try XCTUnwrap(WorkspaceThemes.theme(dark ? "merino-dark":"lavender-postcard"))
            for style in WorkspacePaneStyle.allCases {
                for glass in [false,true] {
                    appearance.paneGlass=glass
                    let sheet=WorkspaceMaterialView(),child=WorkspaceMaterialView(),backdrop=WorkspaceMaterialView()
                    sheet.configure(appearance:appearance,role:.floatingSheet,dark:dark,tint:theme.resolvedRoles.background,radius:10,theme:theme,paneStyle:style)
                    child.configure(appearance:appearance,role:.floatingPane,dark:dark,tint:theme.resolvedRoles.background,radius:0,theme:theme,focused:false,paneStyle:style)
                    backdrop.configure(appearance:appearance,role:.floatingBackdrop,dark:dark,tint:theme.resolvedRoles.background,radius:10,theme:theme,paneStyle:style)
                    if #available(macOS 26.0,*) {XCTAssertEqual(sheet.materialKind,glass ? "liquidGlass":"paint")}
                    XCTAssertEqual(child.materialKind,"paint");XCTAssertEqual(backdrop.materialKind,"visualEffect")
                    XCTAssertEqual(try XCTUnwrap(backdrop.subviews.compactMap{$0 as?NSVisualEffectView}.first).material,.hudWindow)
                    XCTAssertNil(sheet.hitTest(.zero));XCTAssertNil(child.hitTest(.zero));XCTAssertNil(backdrop.hitTest(.zero))
                    let faded=PanePresentation(focused:false,windowActive:true,fade:.surfaceAndContent,fadeInactiveWindows:true,dark:dark,paneStyle:style,floating:true,interface:appearance)
                    XCTAssertEqual(faded.contentOpacity,0.7)
                    let group=WorkspaceFloatingMaterialView(frame:NSRect(x:0,y:0,width:600,height:440))
                    group.configure(appearance:appearance,dark:dark,tint:theme.resolvedRoles.background,theme:theme,active:true,panes:[
                        FloatingMaterialPane(id:UUID(),rect:NSRect(x:0,y:0,width:600,height:220),corners:RectangleCornerRadii(topLeading:10,topTrailing:10),focused:false),
                        FloatingMaterialPane(id:UUID(),rect:NSRect(x:0,y:220,width:600,height:220),corners:RectangleCornerRadii(bottomLeading:10,bottomTrailing:10),focused:true)])
                    group.layoutSubtreeIfNeeded()
                    let materials=group.subviews.compactMap{$0 as?WorkspaceMaterialView}
                    XCTAssertEqual(materials.filter{$0.materialRole=="floatingBackdrop"}.count,1)
                    XCTAssertEqual(materials.filter{$0.materialRole=="floatingSheet"}.count,1)
                    XCTAssertEqual(materials.filter{$0.materialRole=="floatingPane"&&$0.materialKind=="paint"}.count,2)
                    XCTAssertNil(group.hitTest(.zero))
                }
            }
        }
    }
    func testFloatingMaterialFollowsNativeTerminalBeforeTargetLayoutSettles() throws {
        let pane=try TerminalPane(cwd:"/tmp",shell:"/bin/sh");pane.close()
        let terminal=TerminalView(pane:pane)
        var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass;appearance.paneGlass=true
        terminal.interfaceAppearance=appearance;terminal.floating=true
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:600,height:440),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        defer{window.close()}
        let root=MaterialGeometryCanvas(frame:NSRect(x:0,y:0,width:600,height:440));window.contentView=root
        let group=WorkspaceFloatingMaterialView(frame:root.bounds);root.addSubview(group);root.addSubview(terminal)
        terminal.frame=NSRect(x:0,y:36,width:600,height:404)
        group.configure(appearance:appearance,dark:false,tint:0xf7f4fb,theme:WorkspaceThemes.theme("lavender-postcard"),active:true,panes:[
            FloatingMaterialPane(id:pane.id,rect:NSRect(x:0,y:0,width:600,height:220),corners:RectangleCornerRadii(),focused:true,terminal:pane)])
        group.layoutSubtreeIfNeeded()
        let material=try XCTUnwrap(group.subviews.compactMap{$0 as?WorkspaceMaterialView}.first{$0.materialRole=="floatingPane"})
        XCTAssertEqual(material.frame,NSRect(x:0,y:0,width:600,height:440),"The target is already half height; paint must follow the full current foreground")
        terminal.setFrameSize(NSSize(width:600,height:184))
        XCTAssertEqual(material.frame,NSRect(x:0,y:0,width:600,height:220))
        terminal.setFrameOrigin(NSPoint(x:0,y:256))
        XCTAssertEqual(material.frame,NSRect(x:0,y:220,width:600,height:220),"Movement is observed independently of the stale target")
        XCTAssertNil(material.hitTest(.zero));XCTAssertNil(group.hitTest(.zero));XCTAssertFalse(window.isVisible)
    }
    func testFloatingMaterialTransformsHeaderWithTerminalIntoGroupCoordinates() throws {
        let pane=try TerminalPane(cwd:"/tmp",shell:"/bin/sh");pane.close()
        let terminal=TerminalView(pane:pane)
        var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass;appearance.paneGlass=true
        terminal.interfaceAppearance=appearance;terminal.floating=true
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:600,height:440),styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        defer{window.close()}
        let root=MaterialGeometryCanvas(frame:NSRect(x:0,y:0,width:600,height:440));window.contentView=root
        let group=WorkspaceFloatingMaterialView(frame:root.bounds);root.addSubview(group)
        // A newly inserted SwiftUI card scales its header and terminal together,
        // while the shared material group remains in the canvas coordinates.
        let card=MaterialGeometryCanvas(frame:NSRect(x:60,y:40,width:450,height:330))
        card.bounds=NSRect(x:0,y:0,width:600,height:440);root.addSubview(card)
        terminal.frame=NSRect(x:0,y:36,width:600,height:404);card.addSubview(terminal)
        group.configure(appearance:appearance,dark:false,tint:0xf7f4fb,theme:WorkspaceThemes.theme("lavender-postcard"),active:true,panes:[
            FloatingMaterialPane(id:pane.id,rect:root.bounds,corners:RectangleCornerRadii(),focused:true,terminal:pane)])
        group.layoutSubtreeIfNeeded()
        let material=try XCTUnwrap(group.subviews.compactMap{$0 as?WorkspaceMaterialView}.first{$0.materialRole=="floatingPane"})
        XCTAssertEqual(material.frame.minY,40,accuracy:0.001,"The 36-point header must scale to 27 points with the card")
        XCTAssertEqual(material.frame.height,330,accuracy:0.001)
        XCTAssertEqual(material.frame.minX,60,accuracy:0.001)
        XCTAssertEqual(material.frame.width,450,accuracy:0.001)
        XCTAssertFalse(window.isVisible)
    }
    func testClosedFloatingMaterialKeepsOnlyRenderLifetimeAndReapsOnDismantle() throws {
        for style in [WorkspaceAnimationStyle.natural,.off] {
            let pane=try TerminalPane(cwd:"/tmp",shell:"/bin/sh")
            let terminal=TerminalView(pane:pane)
            var appearance=WorkspaceInterfaceAppearance.standard;appearance.style = .glass;appearance.paneGlass=true
            terminal.interfaceAppearance=appearance;terminal.floating=true
            let window=NSWindow(contentRect:NSRect(x:0,y:0,width:600,height:440),styleMask:[.borderless],backing:.buffered,defer:false)
            window.isReleasedWhenClosed=false
            let root=MaterialGeometryCanvas(frame:NSRect(x:0,y:0,width:600,height:440));window.contentView=root
            let group=WorkspaceFloatingMaterialView(frame:root.bounds);root.addSubview(group);root.addSubview(terminal)
            terminal.frame=NSRect(x:0,y:36,width:600,height:404)
            let theme=WorkspaceThemes.theme("lavender-postcard")
            group.configure(appearance:appearance,dark:false,tint:0xf7f4fb,theme:theme,active:true,panes:[FloatingMaterialPane(id:pane.id,rect:root.bounds,corners:RectangleCornerRadii(),focused:true,terminal:pane)],animationStyle:style)
            group.layoutSubtreeIfNeeded()
            let material=try XCTUnwrap(group.subviews.compactMap{$0 as?WorkspaceMaterialView}.first{$0.materialRole=="floatingPane"})
            pane.close()
            group.configure(appearance:appearance,dark:false,tint:0xf7f4fb,theme:theme,active:true,panes:[],animationStyle:style)
            XCTAssertFalse(pane.acceptsInput);XCTAssertFalse(terminal.presentationEligible)
            if style == .natural {XCTAssertTrue(material.superview===group,"Keep background with the retiring foreground surface")}
            else {XCTAssertNil(material.superview,"Motion off has no retiring decoration")}
            terminal.relinquishPresentation()
            XCTAssertNil(material.superview,"Dismantling foreground must synchronously release its background")
            XCTAssertNil(group.hitTest(.zero));window.close()
        }
        let reaped=expectation(description:"Closed retirement fixture PTYs reaped");PTYShutdown.shared.whenFinished{reaped.fulfill()};wait(for:[reaped],timeout:5)
    }

    @MainActor
    func testDynamicLiquidGlassBridgeConfiguresNativeGlassViewOnMacOS26() throws {
        guard #available(macOS 26.0, *) else { return }
        let view = try XCTUnwrap(LiquidGlassSupport.makeDynamicView())
        XCTAssertTrue(LiquidGlassSupport.isGlassEffectView(view))
        let tint = NSColor(srgbRed: 0.4, green: 0.5, blue: 0.9, alpha: 0.35)
        LiquidGlassSupport.setDynamicTintColor(tint, on: view)
        LiquidGlassSupport.setDynamicCornerRadius(12, on: view)
        #if compiler(>=6.2)
        let glass = try XCTUnwrap(view as? NSGlassEffectView)
        XCTAssertNotNil(glass.contentView)
        XCTAssertEqual(glass.style, .regular)
        XCTAssertEqual(glass.tintColor, tint)
        XCTAssertEqual(glass.cornerRadius, 12, accuracy: 0.001)
        LiquidGlassSupport.setDynamicTintColor(nil, on: view)
        XCTAssertNil(glass.tintColor)
        #endif
    }
}
