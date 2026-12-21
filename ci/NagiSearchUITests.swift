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
        tab.tap()

        // Type through the app without tapping the field. This also tests focus
        // on a simulator with a hardware keyboard and no onscreen keyboard.
        app.typeText("726")
        XCTAssertEqual(field.value as? String, "726")
    }
}
