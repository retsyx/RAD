import XCTest
@testable import RAD

final class PartColorPickerTests: XCTestCase {
    func testTypedOpacityAcceptsWholePercentagesWithOrWithoutTheSign() {
        XCTAssertEqual(PartColorPicker.opacity(fromPercent: "40"), 0.4)
        XCTAssertEqual(PartColorPicker.opacity(fromPercent: " 40 % "), 0.4)
        XCTAssertEqual(PartColorPicker.opacity(fromPercent: "39.6%"), 0.4, "Opacity is chosen in whole percentages.")
        XCTAssertEqual(PartColorPicker.opacity(fromPercent: "150"), 1)
        XCTAssertEqual(PartColorPicker.opacity(fromPercent: "-5%"), 0)
        for text in ["", "%", "abc", "nan", "inf"] {
            XCTAssertNil(PartColorPicker.opacity(fromPercent: text), text)
        }
        XCTAssertEqual(PartColorPicker.percentText(0.4), "40%")
    }
}
