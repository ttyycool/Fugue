import XCTest
@testable import Fugue

final class ThemePickerColorTests: XCTestCase {
    func testInternalHexEchoCannotReplaceRequestedOutOfGamutCoordinates() {
        var editing=ThemePickerEditingState(rgb:0x0969da)
        let originalLightness=editing.coordinates.lightness
        var color=editing.coordinates;color.chroma=0.37;color.mapping = .adjustLightness
        XCTAssertEqual(editing.emit(color),0x007aff)
        XCTAssertNil(editing.acceptHex(editing.hex),"A local echo must not be treated as another user edit while its parent still shows the old RGB")
        XCTAssertEqual(editing.coordinates.lightness,originalLightness)
        XCTAssertEqual(editing.coordinates.chroma,0.37)
        editing.receive(0x007aff)
        color=editing.coordinates;color.chroma=0.185
        XCTAssertEqual(editing.emit(color),0x126ad7)
        XCTAssertNil(editing.acceptHex("bad"));XCTAssertEqual(editing.lastEmitted,0x126ad7)
        XCTAssertEqual(editing.acceptHex("#123456"),0x123456)
        XCTAssertEqual(editing.coordinates.rgb,0x123456)
    }
    func testInstalledCursorCoordinatesAndSourceControlSequence() throws {
        var c=ThemePickerColor(rgb:0x0969da)
        XCTAssertEqual(c.lightness,0.5399242238453297,accuracy:1e-8)
        XCTAssertEqual(c.chroma,0.19058426803474363,accuracy:1e-8)
        XCTAssertEqual(c.hue,257.4814566186565,accuracy:1e-8)
        func check(_ actual: UInt32,_ expected: UInt32,file:StaticString=#filePath,line:UInt=#line) {
            for shift in [0,8,16] { XCTAssertLessThanOrEqual(abs(Int((actual>>shift)&255)-Int((expected>>shift)&255)),1,file:file,line:line) }
        }
        let url=try XCTUnwrap(Bundle.module.url(forResource:"reference-theme-chroma-picker-1696",withExtension:"json",subdirectory:"Fixtures"))
        let reference=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:url))as?[String:Any])
        XCTAssertEqual(reference["maximumChroma"]as?Double,ThemePickerColor.maximumChroma)
        for sample in try XCTUnwrap(reference["samples"]as?[[String:Any]]) {
            switch sample["control"]as?String {
            case "chroma":c.chroma=try XCTUnwrap(sample["fraction"]as?Double)*ThemePickerColor.maximumChroma;c.mapping = .adjustLightness
            case "hue":c.hue=try XCTUnwrap(sample["fraction"]as?Double)*360;c.mapping = .adjustLightness
            case "lightness":c.lightness=try XCTUnwrap(sample["fraction"]as?Double);c.mapping = .reduceChroma
            case "plane":let p=try XCTUnwrap(sample["planeUnitPoint"]as?[Double]);c.setPlane(x:p[0],y:p[1])
            default:XCTFail("Unknown installed control")
            }
            check(c.rgb,try XCTUnwrap(ThemeHex.parse(try XCTUnwrap(sample["expectedHex"]as?String))))
        }
    }
    func testSRGBRoundTripAndLightnessEndpointsRetainRequestedHueChroma() {
        for rgb:UInt32 in [0,0xffffff,0x0969da,0x1f2328,0xb6d8ff,0xff0088,0x00ff00,0x0000ff] {
            XCTAssertEqual(ThemePickerColor(rgb:rgb).rgb,rgb)
        }
        var c=ThemePickerColor(rgb:0x0969da);let hue=c.hue,chroma=c.chroma
        c.lightness=0;XCTAssertEqual(c.rgb,0)
        c.lightness=1;XCTAssertEqual(c.rgb,0xffffff)
        XCTAssertEqual(c.hue,hue);XCTAssertEqual(c.chroma,chroma)
        c.lightness=0.5399242238453297;XCTAssertEqual(c.rgb,0x0969da)
    }
}
