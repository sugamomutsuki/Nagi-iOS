import XCTest

final class NagiSearchUITests: XCTestCase {
    @MainActor
    func testSearchTabReselection() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()

        let tab = app.tabBars.buttons["搜索"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.tap()

        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(field.isHittable)
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 0.8))
        XCTAssertTrue(tab.isHittable)
        let idleY = field.frame.midY
        tab.tap()

        // Type through the app without tapping the field. This also tests focus
        // on a simulator with a hardware keyboard and no onscreen keyboard.
        app.typeText("726")
        XCTAssertEqual(field.value as? String, "726")

        // Tap the separate cancel button, not the field's clear-text button.
        for withText in [true, false] {
            if !withText { tab.tap() }
            let cancel = app.buttons.matching(NSPredicate(format: "label IN %@",
                ["Cancel", "取消", "Close", "关闭"])).firstMatch
            if cancel.waitForExistence(timeout: 1) {
                cancel.tap()
            } else {
                let gap = app.frame.maxX - field.frame.maxX
                XCTAssertGreaterThan(gap, 30)
                field.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                    .withOffset(CGVector(dx: gap / 2, dy: 0)).tap()
            }
            XCTAssertTrue(tab.waitForExistence(timeout: 4))
            XCTAssertTrue(tab.isSelected)
            XCTAssertFalse(app.keyboards.firstMatch.exists)
            XCTAssertEqual(field.frame.midY, idleY, accuracy: 2)
            XCTAssertNotEqual(field.value as? String, "726")
        }
    }
}
