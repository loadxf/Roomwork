import XCTest

final class PairingTests: XCTestCase {
    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<4 {
            if element.exists && element.isHittable { return }
            app.scrollViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(element.isHittable)
    }

    @MainActor func testRejectsCleartextBeforeCollectingAnInvitation() {
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairingFixture"]
        app.launch()
        XCTAssertTrue(app.staticTexts["fixture"].waitForExistence(timeout: 8))
        let origin = app.textFields["origin"]
        XCTAssertTrue(origin.waitForExistence(timeout: 8), "Use a fresh unpaired simulator")
        origin.tap()
        origin.typeText("http://127.0.0.1:8765")
        reveal(app.buttons["Review address"], in: app)
        app.buttons["Review address"].tap()
        let error = app.descendants(matching: .any)["address-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 3))
        XCTAssertTrue(error.label.contains("trusted HTTPS"))
        XCTAssertFalse(app.secureTextFields["invitation"].exists)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
    }

    @MainActor func testReviewShowsScopeAndChangingOriginDiscardsCode() {
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairingFixture", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        app.launch()
        XCTAssertTrue(app.staticTexts["fixture"].waitForExistence(timeout: 8))
        let origin = app.textFields["origin"]
        XCTAssertTrue(origin.waitForExistence(timeout: 8))
        origin.tap()
        origin.typeText("https://studio.local:8766")
        reveal(app.buttons["Review address"], in: app)
        app.buttons["Review address"].tap()
        let code = app.secureTextFields["invitation"]
        XCTAssertTrue(app.staticTexts["destination"].exists)
        reveal(code, in: app)
        XCTAssertTrue(code.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Pair this phone"].isEnabled)
        code.tap()
        code.typeText("synthetic")
        reveal(app.buttons["Change address"], in: app)
        XCTAssertTrue(app.buttons["Pair this phone"].isEnabled)
        app.buttons["Change address"].tap()
        app.buttons["Review address"].tap()
        XCTAssertFalse(app.buttons["Pair this phone"].isEnabled)
    }
}
