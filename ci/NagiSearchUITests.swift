import XCTest
import UIKit

final class NagiSearchUITests: XCTestCase {
    // Measure visible glyphs in the same strip on both pages. A hidden
    // title can still reserve its full height in the navigation bar.
    private func titleBounds(_ screen: CGImage, width: CGFloat, bottom: CGFloat) throws -> CGRect {
        let scale = CGFloat(screen.width) / width
        let rect = CGRect(x: 0, y: (bottom - 52) * scale, width: 110 * scale, height: 52 * scale)
        let title = try XCTUnwrap(screen.cropping(to: rect.integral))
        var pixels = [UInt8](repeating: 0, count: 110 * 52)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 110, height: 52,
                bitsPerComponent: 8, bytesPerRow: 110, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(title, in: CGRect(x: 0, y: 0, width: 110, height: 52))
        }
        let darkBackground = pixels[0] < 128
        let ink = pixels.indices.filter { darkBackground ? pixels[$0] > 165 : pixels[$0] < 90 }
        XCTAssertGreaterThan(ink.count, 180)
        let xs = ink.map { $0 % 110 }
        let ys = ink.map { $0 / 110 }
        let left = try XCTUnwrap(xs.min())
        let top = try XCTUnwrap(ys.min())
        return try CGRect(x: left, y: top, width: XCTUnwrap(xs.max()) - left + 1,
                          height: XCTUnwrap(ys.max()) - top + 1)
    }

    @MainActor
    private func checkTitle(_ app: XCUIApplication, field: XCUIElement, settings: CGImage) throws {
        let screen = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
        let bottom = field.frame.minY - 6
        let reference = try titleBounds(settings, width: app.frame.width, bottom: bottom)
        let search = try titleBounds(screen, width: app.frame.width, bottom: bottom)
        XCTAssertEqual(search.midY, reference.midY, accuracy: 2)
        XCTAssertEqual(search.minX, reference.minX, accuracy: 2)
        XCTAssertEqual(search.height, reference.height, accuracy: 2)
    }

    @MainActor
    func testSearchTabReselection() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()

        let tab = app.tabBars.buttons["搜索"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        app.tabBars.buttons["设置"].tap()
        XCTAssertTrue(app.switches.firstMatch.waitForExistence(timeout: 5))
        let settings = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
        tab.tap()

        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(field.isHittable)
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 0.8))
        XCTAssertTrue(tab.isHittable)
        let idleY = field.frame.midY
        let idleWidth = field.frame.width
        try checkTitle(app, field: field, settings: settings)
        tab.tap()

        // Type through the app without tapping the field. This also tests focus
        // on a simulator with a hardware keyboard and no onscreen keyboard.
        app.typeText("726")
        XCTAssertEqual(field.value as? String, "726")

        // Tap the separate cancel button, not the field's clear-text button.
        for withText in [true, false] {
            if !withText { field.tap() }
            // Editing collapses both the toolbar and the large title.
            XCTAssertEqual(idleY - field.frame.midY, 100, accuracy: 14)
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
            try checkTitle(app, field: field, settings: settings)
            XCTAssertNotEqual(field.value as? String, "726")
        }
    }
}
