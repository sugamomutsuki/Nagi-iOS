import XCTest
import UIKit

final class NagiSearchUITests: XCTestCase {
    // A hidden title still reserves its full height. Check the rendered text
    // just above the field on the portrait iPhone, not only the field's frame.
    @MainActor
    private func checkTitle(_ app: XCUIApplication, field: XCUIElement) throws {
        let bottom = field.frame.minY
        let screen = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
        let scale = CGFloat(screen.width) / app.frame.width
        let rect = CGRect(x: 0, y: (bottom - 52) * scale, width: 110 * scale, height: 52 * scale)
        let title = try XCTUnwrap(screen.cropping(to: rect.integral))
        var pixels = [UInt8](repeating: 0, count: 110 * 52)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 110, height: 52,
                bitsPerComponent: 8, bytesPerRow: 110, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(title, in: CGRect(x: 0, y: 0, width: 110, height: 52))
        }
        XCTAssertGreaterThan(pixels.filter { $0 < 90 }.count, 180)
        XCTAssertGreaterThan(pixels.filter { $0 > 165 }.count, 180)
    }

    @MainActor
    func testSearchTabReselection() throws {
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
        let idleWidth = field.frame.width
        try checkTitle(app, field: field)
        tab.tap()

        // Type through the app without tapping the field. This also tests focus
        // on a simulator with a hardware keyboard and no onscreen keyboard.
        app.typeText("726")
        XCTAssertEqual(field.value as? String, "726")

        // Tap the separate cancel button, not the field's clear-text button.
        for withText in [true, false] {
            if !withText { field.tap() }
            // Both reselecting the tab and tapping the field should move the
            // search bar up into the space formerly occupied by the title.
            XCTAssertEqual(idleY - field.frame.midY, 50, accuracy: 14)
            XCTAssertLessThan(field.frame.width, idleWidth)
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
            XCTAssertEqual(field.frame.width, idleWidth, accuracy: 2)
            try checkTitle(app, field: field)
            XCTAssertNotEqual(field.value as? String, "726")
        }
    }
}
