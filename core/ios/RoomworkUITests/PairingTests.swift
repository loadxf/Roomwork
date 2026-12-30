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
    @MainActor private func launch(extra: [String] = [], probe: Int? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairingFixture"] + extra
        app.launch()
        let foreground = app.wait(for: .runningForeground, timeout: 15)
        let stage = foreground ? "" : observe(app, probe ?? (extra.isEmpty ? 3 : 4), "unpaired:foreground")
        XCTAssertTrue(foreground, "The pairing app must reach the foreground " + stage)
        let found = app.staticTexts["fixture"].waitForExistence(timeout: 8)
        let report = found ? "" : observe(app, probe ?? (extra.isEmpty ? 3 : 4), "unpaired:fixture")
        XCTAssertTrue(found, report)
        return app
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication,
                                   file: StaticString = #filePath, line: UInt = #line) {
        if element.exists && element.isHittable { return }
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 5), file: file, line: line)
        let keyboard = app.keyboards.firstMatch

        func valid(_ rect: CGRect) -> Bool {
            !rect.isInfinite && rect.size.width > 0 && rect.size.height > 0 &&
                rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite
        }

        for swipes in 0...4 {
            let present = element.waitForExistence(timeout: 1)
            let frame = scroll.frame
            let window = app.frame
            let keys = keyboard.exists ? keyboard.frame : nil
            var visible = CGRect.zero
            if valid(frame), valid(window), keys.map(valid) ?? true {
                visible = scroll.frame.intersection(app.frame)
                if let keys, keys.intersects(visible) {
                    visible.size.height = max(0, keys.minY - visible.minY)
                }
                if !valid(visible) || !frame.contains(visible) || !window.contains(visible) ||
                    visible.width < 44 || visible.height < 44 {
                    visible = .zero
                }
            }

            @MainActor func point(_ fraction: CGFloat) -> XCUICoordinate {
                // XCTest offsets are relative to the entire scroll view, including its obscured area.
                let x = (visible.midX - frame.minX) / frame.width
                let y = (visible.minY + fraction * visible.height - frame.minY) / frame.height
                return scroll.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
            }

            switch RevealStep.next(frame: present ? element.frame : nil, viewport: visible,
                                   hittable: present && element.isHittable, swipes: swipes) {
            case .ready: return
            case .up: point(0.72).press(forDuration: 0.05, thenDragTo: point(0.27))
            case .down: point(0.27).press(forDuration: 0.05, thenDragTo: point(0.72))
            case .exhausted:
                XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 2), file: file, line: line)
                return
            }
        }
        XCTFail("Unable to reveal the requested control", file: file, line: line)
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

    @MainActor private func paired(emptyWork: Bool = false, light: Bool = false, probe: Int? = nil) -> XCUIApplication {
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
        if light { app.launchArguments[2] = "Light" }
        app.launchEnvironment["FIXTURE_ROOM"] = #"""
        {"room":{"room_id":"room_demo","visibility":"solo","name":"Demo Python","template":"starter","audience_epoch":1,
                 "bots":[{"bot_id":"bot_one","role":"coder","name":"Coder"},{"bot_id":"bot_two","role":"checker","name":"Checker"}]},
         "cursor":"cur_room","notes":[],"objectives":[]}
        """#
        if emptyWork {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
            app.launchEnvironment["FIXTURE_LIST"] = #"{"proposals":[]}"#
        }
        app.launch()
        let found = app.staticTexts["Offline paired fixture"].waitForExistence(timeout: 15)
        let report = found ? "" : observe(app, probe ?? (emptyWork ? 1 : 2), "paired:fixture")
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

    @MainActor func testSlowOfflineLockedRecoveryKeepsResetConfirmationAndEntersPairView() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairedFixture", "-SlowOfflineRecovery"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        let warning = app.descendants(matching: .any)["access-warning"]
        XCTAssertTrue(warning.waitForExistence(timeout: 12))
        XCTAssertTrue(warning.label.contains("Host unreachable"))
        let retry = app.buttons["Check access again"]
        let reset = app.buttons["Reset this phone"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        let checking = app.staticTexts["access-progress"]
        XCTAssertTrue(checking.waitForExistence(timeout: 20))
        XCTAssertTrue(warning.exists)
        XCTAssertTrue(app.staticTexts["stop-disclaimer"].exists)
        XCTAssertTrue(retry.exists)
        XCTAssertFalse(retry.isEnabled)
        XCTAssertTrue(reset.isHittable)
        reset.tap()
        let erase = app.buttons["Erase local pairing and drafts"]
        XCTAssertTrue(erase.wait(for: \.isHittable, toEqual: true, timeout: 5))
        // A pending eight-second request and the five-second poll both fit inside this window.
        XCTAssertFalse(erase.waitForNonExistence(timeout: 16))
        XCTAssertTrue(erase.isHittable)
        erase.tap()
        XCTAssertTrue(app.textFields["origin"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["recovery-poll-observed"].waitForExistence(timeout: 5))
        let feedback = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Local pairing removed.")
        ).firstMatch
        XCTAssertTrue(feedback.waitForExistence(timeout: 5))
        XCTAssertFalse(reset.exists)
    }

    @MainActor private func captureScreen(_ name: String, app: XCUIApplication, showing element: XCUIElement,
                                          file: StaticString = #filePath, line: UInt = #line) {
        guard app.state == .runningForeground, element.exists, element.isHittable,
              app.frame.intersects(element.frame), !app.alerts.firstMatch.exists,
              app.state == .runningForeground else {
            XCTFail("Expected foreground fixture view", file: file, line: line)
            return
        }
        let attachment = XCTAttachment(data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        guard app.state == .runningForeground else {
            XCTFail("Fixture lost foreground", file: file, line: line)
            return
        }
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor private func checkTarget(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 5), file: file, line: line)
        XCTAssertGreaterThanOrEqual(element.frame.width, 44, file: file, line: line)
        XCTAssertGreaterThanOrEqual(element.frame.height, 44, file: file, line: line)
    }

    @MainActor func testVisualDarkAudiencesAndLandscapeTyping() {
        let app = paired(probe: 6)
        app.tabBars.buttons["Rooms"].tap()
        let room = app.buttons["room-room_demo"]
        checkTarget(room)
        room.tap()
        let shared = app.buttons["New task via Private PM"]
        XCTAssertTrue(shared.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(app.navigationBars["Demo Python"].exists)
        captureScreen("shared-dark", app: app, showing: shared)

        app.tabBars.buttons["Private PM"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "composer").firstMatch
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Private PM"].isSelected)
        captureScreen("private-dark", app: app, showing: field)

        let old = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = old }
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        reveal(field, in: app)
        field.tap()
        field.typeText("Test")
        let keys = app.keyboards.firstMatch
        XCTAssertTrue(keys.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "Test")
        let scroll = app.scrollViews.firstMatch
        let visible = scroll.frame.intersection(app.frame)
        XCTAssertGreaterThanOrEqual(min(visible.maxY, keys.frame.minY) - visible.minY, 44)
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(field.frame.intersection(visible).isEmpty)
        XCTAssertLessThan(field.frame.minY, keys.frame.minY)
        captureScreen("typing-wide", app: app, showing: field)
        let send = app.buttons["Send to PM"]
        reveal(send, in: app)
        checkTarget(send)
    }

    @MainActor func testVisualLightTabsAndWorkTargets() {
        let app = paired(light: true, probe: 7)
        let proposal = app.descendants(matching: .any)["proposal-pr_demo"]
        XCTAssertTrue(proposal.waitForExistence(timeout: 8))
        checkTarget(proposal)
        checkTarget(app.buttons["Refresh"])
        for name in ["Work", "Private PM", "Rooms", "Personal"] {
            XCTAssertTrue(app.tabBars.buttons[name].isHittable)
        }
        XCTAssertTrue(app.tabBars.buttons["Work"].isSelected)
        captureScreen("work-light", app: app, showing: proposal)
        app.tabBars.buttons["Personal"].tap()
        checkTarget(app.buttons["checklist-itm_one"])
    }

    @MainActor func testVisualLockedAtLargeType() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairedFixture", "-SlowOfflineRecovery",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityMedium"]
        app.launch()
        let warning = app.descendants(matching: .any)["access-warning"]
        XCTAssertTrue(warning.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertTrue(warning.label.contains("Host unreachable"))
        XCTAssertFalse(app.navigationBars.firstMatch.exists)
        captureScreen("locked-large", app: app, showing: warning)
        let reset = app.buttons["Reset this phone"]
        reveal(reset, in: app)
        checkTarget(reset)
    }

    @MainActor func testVisualPairingErrorWithKeyboardAndCorrection() {
        let app = launch(extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityMedium"], probe: 9)
        let origin = app.textFields["origin"]
        reveal(origin, in: app)
        origin.tap()
        origin.typeText("demo")
        let review = app.buttons["Review address"]
        reveal(review, in: app)
        checkTarget(review)
        review.tap()
        let error = app.descendants(matching: .any)["address-error"]
        XCTAssertTrue(error.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(error.label.contains("trusted HTTPS"))
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertLessThan(error.frame.midY, keyboard.frame.minY)
        XCTAssertFalse(app.secureTextFields["invitation"].exists)
        captureScreen("address-large", app: app, showing: error)
        reveal(origin, in: app)
        origin.tap()
        origin.typeText("x")
        XCTAssertTrue(error.waitForNonExistence(timeout: 3))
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
