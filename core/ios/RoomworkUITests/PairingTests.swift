import Foundation
import XCTest

private enum RevealStep {
    case ready, up, down, exhausted

    static func next(frame: CGRect?, viewport: CGRect, hittable: Bool, swipes: Int) -> Self {
        if hittable { return .ready }
        guard swipes < 4, !viewport.isEmpty else { return .exhausted }
        guard let frame, !frame.isEmpty else { return .up }
        return frame.midY < viewport.midY ? .down : .up
    }
}

final class PairingTests: XCTestCase {
    @MainActor private func launch(extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairingFixture"] + extra
        app.launch()
        let foreground = app.wait(for: .runningForeground, timeout: 15)
        let stage = foreground ? "" : observe(app, extra.isEmpty ? 3 : 4, "unpaired:foreground")
        XCTAssertTrue(foreground, "The pairing app must reach the foreground " + stage)
        let found = app.staticTexts["fixture"].waitForExistence(timeout: 8)
        let report = found ? "" : observe(app, extra.isEmpty ? 3 : 4, "unpaired:fixture")
        XCTAssertTrue(found, report)
        return app
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        if element.exists && element.isHittable { return }
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 5))
        let keyboard = app.keyboards.firstMatch
        for swipes in 0...4 {
            let present = element.waitForExistence(timeout: 1)
            var visible = scroll.frame.intersection(app.frame)
            if keyboard.exists && keyboard.frame.intersects(visible) {
                visible.size.height = max(0, keyboard.frame.minY - visible.minY)
            }
            switch RevealStep.next(frame: present ? element.frame : nil, viewport: visible,
                                   hittable: present && element.isHittable, swipes: swipes) {
            case .ready: return
            case .up: scroll.swipeUp()
            case .down: scroll.swipeDown()
            case .exhausted:
                XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 2))
                return
            }
        }
        XCTFail("Unable to reveal the requested control")
    }

    @MainActor func testRejectsCleartextBeforeCollectingAnInvitation() {
        let app = launch()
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
        let app = launch(extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"])
        let origin = app.textFields["origin"]
        XCTAssertTrue(origin.waitForExistence(timeout: 8))
        reveal(origin, in: app)
        origin.tap()
        origin.typeText("https://studio.local:8766")
        reveal(app.buttons["Review address"], in: app)
        app.buttons["Review address"].tap()
        let code = app.secureTextFields["invitation"]
        XCTAssertTrue(app.staticTexts["destination"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["destination"].label, "https://studio.local:8766")
        XCTAssertTrue(app.staticTexts["phone-scope"].label.contains("Only desktop can invite other devices."))
        reveal(code, in: app)
        XCTAssertTrue(code.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Pair this phone"].isEnabled)
        code.tap()
        code.typeText("synthetic")
        reveal(app.buttons["Change address"], in: app)
        XCTAssertTrue(app.buttons["Pair this phone"].isEnabled)
        app.buttons["Change address"].tap()
        reveal(app.buttons["Review address"], in: app)
        app.buttons["Review address"].tap()
        reveal(code, in: app)
        XCTAssertTrue(code.exists)
        XCTAssertFalse(app.buttons["Pair this phone"].isEnabled)
    }

    @MainActor private func paired(emptyWork: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairedFixture", "-AppleInterfaceStyle", "Dark"]
        app.launchEnvironment["FIXTURE_INBOX"] = #"""
        {"version":"local/1","cursor":"cur_test","device_id":"dev_demo","admin":false,"runner_available":true,
         "runner_detail":"Local deterministic runner","provider":"None · local only","intakes":[],"objectives":[],
         "rooms":[{"room_id":"room_demo","visibility":"solo","name":"Demo Python","template":"starter","audience_epoch":1,
                   "bots":[{"bot_id":"bot_one","role":"coder","name":"Coder"},{"bot_id":"bot_two","role":"checker","name":"Checker"}]}],
         "items":[{"item_id":"itm_one","text":"Inspect settings","created_at":"","done":false,"revision":1},
                  {"item_id":"itm_two","text":"Inspect settings","created_at":"","done":false,"revision":2},
                  {"item_id":"itm_long","text":"Inspect settings for tomorrow’s project and review every change before the handoff","created_at":"","done":false,"revision":3}]}
        """#
        app.launchEnvironment["FIXTURE_CAPS"] = #"""
        {"version":"proposal/1","manual_available":true,"native_available":false,"native_detail":"Off",
         "model":"gpt-6.3-astra","effort":"xhigh","can_invite":false}
        """#
        app.launchEnvironment["FIXTURE_LIST"] = #"""
        {"proposals":[{"proposal_id":"pr_demo","room_id":"room_demo","mode":"manual","state":"checking",
         "stop_state":"active","status":"Checking","provider_state":"not_started","billing_state":"not_applicable",
         "created_at":"","updated_at":"","revision":4,"can_stop":true,"timeline":[],"receipt_id":null}]}
        """#
        if emptyWork {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
            app.launchEnvironment["FIXTURE_LIST"] = #"{"proposals":[]}"#
        }
        app.launch()
        let found = app.staticTexts["Offline paired fixture"].waitForExistence(timeout: 15)
        let report = found ? "" : observe(app, emptyWork ? 1 : 2, "paired:fixture")
        XCTAssertTrue(found, report)
        return app
    }

    @MainActor func testOfflinePairedPhoneShowsAuthorizedWorkAndPersonalInDarkMode() {
        let app = paired()
        let row = app.descendants(matching: .any)["proposal-pr_demo"]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        XCTAssertTrue(row.label.contains("Demo Python"))
        XCTAssertTrue(row.label.contains("Manual replacement"))
        XCTAssertTrue(row.label.contains("Checking"))
        XCTAssertTrue(app.buttons["Stop · proposal pr_demo, revision 4"].exists)
        app.tabBars.buttons["Personal"].tap()
        let item = app.buttons["checklist-itm_one"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        XCTAssertEqual(item.label, "Inspect settings")
        XCTAssertEqual(item.value as? String, "Open")
        XCTAssertFalse(row.isHittable)
        reveal(item, in: app)
        item.tap()
        let done = app.buttons.matching(NSPredicate(format: "identifier == %@ AND value == %@", "checklist-itm_one", "Completed"))
        XCTAssertTrue(done.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["checklist-itm_two"].label, "Inspect settings")
        XCTAssertEqual(app.buttons["checklist-itm_two"].value as? String, "Open")
        let longer = app.buttons["checklist-itm_long"]
        reveal(longer, in: app)
        XCTAssertEqual(longer.label, "Inspect settings for tomorrow’s project and review every change before the handoff")
        XCTAssertEqual(longer.value as? String, "Open")
    }

    @MainActor func testEmptyWorkActionsUseExistingTabsAtAccessibilitySize() {
        let app = paired(emptyWork: true)
        for (title, destination) in [("Message PM privately", "Private PM"), ("Save a personal item", "Personal")] {
            let action = app.buttons[title]
            reveal(action, in: app)
            XCTAssertTrue(action.exists)
            action.tap()
            XCTAssertTrue(app.tabBars.buttons[destination].wait(for: \.isSelected, toEqual: true, timeout: 5))
            XCTAssertTrue(app.tabBars.buttons[destination].isSelected)
            app.tabBars.buttons["Work"].tap()
            XCTAssertTrue(app.tabBars.buttons["Work"].wait(for: \.isSelected, toEqual: true, timeout: 5))
        }
    }
}

extension PairingTests {
    // Indices follow the sorted test declarations. Preserve state before any accessibility query.
    @MainActor private func observe(_ app: XCUIApplication, _ index: Int, _ stage: String) -> String {
        let state = app.state
        let name: String
        switch state {
        case .unknown: name = "unknown"
        case .notRunning: name = "notRunning"
        case .runningBackgroundSuspended: name = "runningBackgroundSuspended"
        case .runningBackground: name = "runningBackground"
        case .runningForeground: name = "runningForeground"
        @unknown default: name = "unknown"
        }
        let prefix = "RWUI:\(index):\(stage):\(name):"
        NSLog("%@", prefix + "-")
        guard state == .runningForeground else { return prefix + "-" }
        let all = app.descendants(matching: .any)
        let elements = [
            app.windows.firstMatch,
            all.matching(NSPredicate(format: "label == %@", "Roomwork locked")).firstMatch,
            all.matching(NSPredicate(format: "label == %@ OR label == %@", "Checking access…", "Check access again")).firstMatch,
            app.textFields.matching(identifier: "origin").firstMatch,
            all.matching(NSPredicate(format: "label == %@", "Offline pairing fixture")).firstMatch,
            all.matching(NSPredicate(format: "identifier == %@", "fixture")).firstMatch,
            all.matching(NSPredicate(format: "label == %@", "Offline paired fixture")).firstMatch,
            app.tabBars.firstMatch
        ]
        var bits = ""
        for element in elements {
            guard app.state == .runningForeground else { break }
            bits += element.exists ? "1" : "0"
        }
        let report = prefix + bits.padding(toLength: elements.count, withPad: "?", startingAt: 0)
        NSLog("%@", report)
        return report
    }
}
