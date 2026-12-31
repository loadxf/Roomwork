import Foundation
import XCTest
import UIKit
import ImageIO

private extension CGRect {
    var usable: Bool {
        !isInfinite && size.width > 0 && size.height > 0 &&
            minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite
    }

    // 1e-8 pt covers subtraction and re-addition at @3x without admitting a physical pixel.
    func encloses(_ other: CGRect) -> Bool {
        usable && other.usable && minX <= other.minX + 1e-8 && minY <= other.minY + 1e-8
            && maxX + 1e-8 >= other.maxX && maxY + 1e-8 >= other.maxY
    }

    func matches(_ other: CGRect) -> Bool { encloses(other) && other.encloses(self) }

    var targetSized: Bool { usable && width + 1e-8 >= 44 && height + 1e-8 >= 44 }

    func visible(in window: CGRect, nav: CGRect?, tab: CGRect?, keys: CGRect?) -> CGRect {
        guard usable, window.usable else { return .zero }
        let area = intersection(window)
        guard area.usable,
              [nav, tab, keys].compactMap({ $0 }).allSatisfy({ $0.usable && window.encloses($0) }) else {
            return .zero
        }
        let top = max(area.minY, nav?.maxY ?? area.minY)
        let bottom = min(area.maxY, tab?.minY ?? area.maxY, keys?.minY ?? area.maxY)
        let result = CGRect(x: area.minX, y: top, width: area.width, height: bottom - top)
        guard result.targetSized, encloses(result), window.encloses(result) else { return .zero }
        return result
    }
}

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
    @MainActor override func setUp() async throws {
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor override func tearDown() async throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        if app.state == .runningForeground { waitForShape(app) }
    }

    // The waiter pumps the main run loop. Only its main-loop timer reads XCTest state.
    @MainActor private func until(timeout: TimeInterval = 8, _ condition: @escaping @MainActor () -> Bool) -> Bool {
        if condition() { return true }
        let ready = XCTestExpectation(description: "Fixture condition")
        let timer = Timer(timeInterval: 0.075, repeats: true) { timer in
            MainActor.assumeIsolated {
                if condition() {
                    timer.invalidate()
                    ready.fulfill()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        return XCTWaiter.wait(for: [ready], timeout: timeout) == .completed
    }

    @MainActor private func stable(timeout: TimeInterval = 8, _ sample: @escaping @MainActor () -> [CGRect]?) -> Bool {
        var firstStable: ContinuousClock.Instant?
        var baseline = [CGRect]()
        return until(timeout: timeout) {
            guard let frames = sample(), !frames.isEmpty, frames.allSatisfy(\.usable) else {
                firstStable = nil
                return false
            }
            if let start = firstStable, frames.count == baseline.count,
               zip(frames, baseline).allSatisfy({ $0.0.matches($0.1) }) {
                return start.duration(to: ContinuousClock.now) >= .milliseconds(225)
            }
            firstStable = ContinuousClock.now
            baseline = frames
            return false
        }
    }

    @MainActor private func waitForShape(_ app: XCUIApplication, wide: Bool = false, expected: String? = nil) {
        XCTAssertTrue(stable {
            guard app.state == .runningForeground,
                  XCUIDevice.shared.orientation == (wide ? .landscapeLeft : .portrait) else { return nil }
            if let expected, !self.traits(app, expected).exists { return nil }
            let frame = app.frame
            return (wide ? frame.width > frame.height : frame.height > frame.width) ? [frame] : nil
        }, "Expected foreground fixture orientation and traits")
    }

    @MainActor private func activePage(_ app: XCUIApplication, tab: String, id: String) -> XCUIElement {
        let pages = app.scrollViews.matching(identifier: id)
        XCTAssertTrue(until(timeout: 5) {
            app.tabBars.buttons[tab].isSelected && pages.count == 1 && pages.element.frame.usable
                && app.frame.intersects(pages.element.frame)
        })
        return pages.element
    }

    @MainActor private func traits(_ app: XCUIApplication, _ expected: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "fixture-traits-" + expected).firstMatch
    }

    @MainActor private func launch(extra: [String] = [], probe: Int? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairingFixture"] + extra
        app.launchArguments.append("-VisualFixture")
        app.launch()
        let foreground = app.wait(for: .runningForeground, timeout: 15)
        let stage = foreground ? "" : observe(app, probe ?? (extra.isEmpty ? 3 : 4), "unpaired:foreground")
        XCTAssertTrue(foreground, "The pairing app must reach the foreground " + stage)
        let found = app.staticTexts["fixture"].waitForExistence(timeout: 8)
        let report = found ? "" : observe(app, probe ?? (extra.isEmpty ? 3 : 4), "unpaired:fixture")
        XCTAssertTrue(found, report)
        let expected = probe == 9 ? "light-ax1-regular" : (extra.isEmpty ? "light-large-regular" : "light-xxxl-regular")
        waitForShape(app, expected: expected)
        return app
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication, scoped: XCUIElement? = nil,
                                   file: StaticString = #filePath, line: UInt = #line) {
        if scoped == nil && element.exists && element.isHittable { return }
        let scroll = scoped ?? app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 5), file: file, line: line)
        let keyboard = app.keyboards.firstMatch

        for swipes in 0...4 {
            let present = element.waitForExistence(timeout: 1)
            let frame = scroll.frame
            let window = app.frame
            let keys = keyboard.exists ? keyboard.frame : nil
            let bar = app.tabBars.firstMatch
            let nav = app.navigationBars.firstMatch
            let tab = scoped != nil && bar.exists ? bar.frame : nil
            let header = scoped != nil && nav.exists ? nav.frame : nil
            let visible = frame.visible(in: window, nav: header, tab: tab, keys: keys)

            @MainActor func point(_ fraction: CGFloat) -> XCUICoordinate {
                // XCTest offsets are relative to the entire scroll view, including its obscured area.
                let x = (visible.midX - frame.minX) / frame.width
                let y = (visible.minY + fraction * visible.height - frame.minY) / frame.height
                return scroll.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
            }

            switch RevealStep.next(frame: present ? element.frame : nil, viewport: visible,
                                   hittable: present && element.isHittable && (scoped == nil || visible.encloses(element.frame)),
                                   swipes: swipes) {
            case .ready: return
            case .up: point(0.72).press(forDuration: 0.05, thenDragTo: point(0.27))
            case .down: point(0.27).press(forDuration: 0.05, thenDragTo: point(0.72))
            case .exhausted:
                XCTAssertTrue(until(timeout: 2) {
                    guard element.exists && element.isHittable else { return false }
                    if scoped == nil { return true }
                    let clip = scroll.frame.visible(in: app.frame, nav: nav.exists ? nav.frame : nil,
                                                    tab: bar.exists ? bar.frame : nil, keys: keyboard.exists ? keyboard.frame : nil)
                    return clip.encloses(element.frame)
                }, file: file, line: line)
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
        app.launchArguments.append("-VisualFixture")
        if !light { app.launchArguments.append("-FixtureDark") }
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
        let expected = light ? "light-large-regular" : (emptyWork ? "dark-ax5-regular" : "dark-large-regular")
        waitForShape(app, expected: expected)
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

    // Reject predictive text, AutoFill and unknown keys. An extra window may contain
    // only transparent accessibility containers leading to the verified keyboard.
    private func keyboardNode(_ type: XCUIElement.ElementType, label: String = "", title: String = "",
                              placeholder: String? = nil, identifier: String = "", value: Any? = nil,
                              leaf: Bool = false, inside: Bool = false, root: Bool = false) -> Bool {
        guard placeholder == nil || placeholder == "" else { return false }
        switch type {
        case .keyboard:
            return !inside && !leaf && value == nil && (label.isEmpty || label == "Keyboard")
                && (title.isEmpty || title == "Keyboard") && (identifier.isEmpty || identifier == "Keyboard")
        case .key, .button:
            guard inside, leaf, label.utf8.allSatisfy({ $0 < 128 }),
                  title.isEmpty || title == label, identifier.isEmpty || identifier == label else { return false }
            let allowed = ["shift", "delete", "space", "return", "go", "more", "numbers", "123",
                           "emoji", "dictate", "dictation", "next keyboard", ".", "/", ":", ".com", "-", "@"]
            let key = label.lowercased()
            let letter = key.utf8.count == 1 && key.utf8.allSatisfy { (97...122).contains($0) }
            guard letter || allowed.contains(key) else { return false }
            guard let value else { return true }
            guard let text = value as? String else { return false }
            return ["", "0", "1", label, key].contains(text)
        case .window, .other:
            return (type == .other || (root && !inside)) && !leaf && value == nil
                && label.isEmpty && title.isEmpty && identifier.isEmpty
        default: return false
        }
    }

    @MainActor private func keyboardOnly(_ node: XCUIElementSnapshot, inside: Bool = false, depth: Int = 0) -> Bool {
        guard depth <= 24, node.elementType != .keyboard || node.frame.usable,
              keyboardNode(node.elementType, label: node.label, title: node.title, placeholder: node.placeholderValue,
                           identifier: node.identifier, value: node.value, leaf: node.children.isEmpty,
                           inside: inside, root: depth == 0) else { return false }
        return node.children.allSatisfy { keyboardOnly($0, inside: inside || node.elementType == .keyboard, depth: depth + 1) }
    }

    private func emptyComposer(_ value: Any?) -> Bool {
        guard let value else { return true }
        guard let text = value as? String else { return false }
        return text.isEmpty || text == "Message PM privately"
    }

    private func assertCaptureBoundaries() {
        XCTAssertTrue(keyboardNode(.window, root: true))
        XCTAssertTrue(keyboardNode(.keyboard, label: "Keyboard"))
        XCTAssertTrue(keyboardNode(.key, label: "A", title: "A", identifier: "A", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.window, inside: true))
        XCTAssertFalse(keyboardNode(.window))
        XCTAssertFalse(keyboardNode(.keyboard, inside: true))
        XCTAssertFalse(keyboardNode(.secureTextField, inside: true))
        XCTAssertFalse(keyboardNode(.other, title: "Unexpected"))
        XCTAssertFalse(keyboardNode(.keyboard, placeholder: "Unexpected"))
        XCTAssertFalse(keyboardNode(.window, identifier: "Unexpected", root: true))
        XCTAssertFalse(keyboardNode(.key, label: "a", title: "Unexpected", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.button, label: "go", identifier: "Unexpected", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.key, label: "a", value: 1, leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.key, label: "a", inside: true))
        XCTAssertTrue(emptyComposer(nil) && emptyComposer("Message PM privately"))
        XCTAssertFalse(emptyComposer(1) || emptyComposer("Unexpected"))
    }

    @MainActor private func captureScreen(_ name: String, app: XCUIApplication, showing element: XCUIElement,
                                          expected: String, input: String? = nil,
                                          file: StaticString = #filePath, line: UInt = #line) {
        #if targetEnvironment(simulator)
        let marker = traits(app, expected)
        let wide = expected.hasSuffix("-compact")
        let dark = expected.hasPrefix("dark-")
        @MainActor func missing(_ reason: String) {
            // A refused frame must fail the test without aborting independent checks.
            let previous = continueAfterFailure
            continueAfterFailure = true
            XCTFail("Synthetic frame unavailable: " + name + " " + reason, file: file, line: line)
            continueAfterFailure = previous
        }
        guard element.exists, let subject = try? element.snapshot() else { return missing("target") }
        var sample: (CGRect, CGRect, CGRect, CGRect?)?
        guard stable(timeout: 5, {
            guard app.state == .runningForeground, marker.exists, element.exists,
                  app.keyboards.count == (input == nil ? 0 : 1),
                  element.elementType == subject.elementType, element.identifier == subject.identifier,
                  element.label == subject.label,
                  XCUIDevice.shared.orientation == (wide ? .landscapeLeft : .portrait),
                  wide ? app.frame.width > app.frame.height : app.frame.height > app.frame.width else { return nil }
            let frames = (app.frame, marker.frame, element.frame, input == nil ? nil : app.keyboards.element.frame)
            sample = frames
            return [frames.0, frames.1, frames.2, frames.3].compactMap { $0 }
        }), let (frame, anchor, target, keys) = sample else { return missing("traits") }
        let display = UIScreen.main.bounds.size
        let scale = UIScreen.main.scale
        let markerID = "fixture-traits-" + expected

        @MainActor func owned() -> Bool {
            guard app.state == .runningForeground, marker.exists, app.frame.matches(frame), frame.encloses(anchor),
                  anchor.matches(marker.frame), abs(frame.minX) < 1e-8, abs(frame.minY) < 1e-8,
                  abs(min(display.width, display.height) - min(frame.width, frame.height)) < 1e-8,
                  abs(max(display.width, display.height) - max(frame.width, frame.height)) < 1e-8,
                  XCUIDevice.shared.orientation == (wide ? .landscapeLeft : .portrait),
                  app.alerts.count == 0, app.sheets.count == 0, app.popovers.count == 0,
                  app.menus.count == 0, app.secureTextFields.count == 0, app.webViews.count == 0,
                  app.descendants(matching: .any).matching(identifier: markerID).count == 1,
                  element.exists, element.elementType == subject.elementType, element.identifier == subject.identifier,
                  element.label == subject.label, target.matches(element.frame), frame.encloses(target),
                  app.keyboards.count == (input == nil ? 0 : 1) else { return false }
            if let input {
                let keyboard = app.keyboards.element
                guard let keys, let tree = try? keyboard.snapshot(), keys.matches(tree.frame), frame.encloses(tree.frame),
                      abs(tree.frame.maxY - frame.maxY) < 1e-8, abs(tree.frame.width - frame.width) < 1e-8,
                      tree.elementType == .keyboard, keyboardOnly(tree), keyboard.keys.count >= 26,
                      (input == "Test" || input == "demo") else { return false }
            }
            let editable = [app.textFields, app.textViews, app.searchFields].flatMap { $0.allElementsBoundByIndex }
            let expectedField = input == "demo" ? "origin" : "composer"
            if input != nil || element.identifier == "composer" {
                guard editable.count == 1, editable.first?.identifier == expectedField else { return false }
                if input == nil && !emptyComposer(editable[0].value) { return false }
            } else if editable.count != 0 { return false }
            var found = false
            for window in app.windows.allElementsBoundByIndex {
                let marks = window.descendants(matching: .any).matching(identifier: markerID)
                if marks.count == 0 {
                    guard input != nil, window.keyboards.count == 1, let tree = try? window.snapshot(),
                          tree.elementType == .window, keyboardOnly(tree), frame.encloses(window.frame),
                          window.keyboards.element.frame.matches(app.keyboards.element.frame) else { return false }
                    continue
                }
                guard !found, marks.count == 1, window.frame.matches(frame), marks.element.frame.matches(anchor),
                      marks.element.label == "Offline display" else { return false }
                let targets = window.descendants(matching: subject.elementType).matching(
                    NSPredicate(format: "identifier == %@ AND label == %@", subject.identifier, subject.label))
                guard targets.count == 1, target.matches(targets.element.frame) else { return false }
                if let input {
                    let fields = window.descendants(matching: .any).matching(identifier: expectedField)
                    guard fields.count == 1, fields.element.value as? String == input else { return false }
                }
                found = true
            }
            return found && (input == "Test" || (element.isHittable && frame.intersects(element.frame)))
                && app.state == .runningForeground && frame.matches(app.frame)
        }

        guard owned() else { return missing("ownership") }
        let image = XCUIScreen.main.screenshot().image
        guard owned(), let raw = image.cgImage else { return missing("ownership") }
        let swapped: Bool
        switch image.imageOrientation {
        case .up, .down: swapped = false
        case .left, .right: swapped = true
        default: return missing("orientation")
        }
        let pixels = CGSize(width: swapped ? raw.height : raw.width, height: swapped ? raw.width : raw.height)
        guard scale == 2 || scale == 3, abs(pixels.width - frame.width * scale) < 1e-8,
              abs(pixels.height - frame.height * scale) < 1e-8 else { return missing("extent") }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let upright = UIGraphicsImageRenderer(size: pixels, format: format).image { _ in
            UIImage(cgImage: raw, scale: 1, orientation: image.imageOrientation).draw(at: .zero)
        }
        let encoded = NSMutableData()
        guard let bitmap = upright.cgImage, uprightMarker(bitmap, anchor: anchor, scale: scale), populated(bitmap, dark: dark),
              let output = CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil)
        else { return missing("pixels") }
        CGImageDestinationAddImage(output, bitmap, nil)
        guard CGImageDestinationFinalize(output) else { return missing("encoding") }
        let data = encoded as Data
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        #else
        XCTFail("Simulator required", file: file, line: line)
        #endif
    }

    private func uprightMarker(_ image: CGImage, anchor: CGRect, scale: CGFloat) -> Bool {
        let sample = CGRect(x: floor(anchor.midX * scale), y: floor(anchor.midY * scale), width: 1, height: 1)
        guard sample.midX < CGFloat(image.width) / 2, sample.midY < CGFloat(image.height) / 2,
              let pixel = image.cropping(to: sample) else { return false }
        var rgba = [UInt8](repeating: 0, count: 4)
        return rgba.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return buffer[0] > 220 && buffer[1] < 40 && buffer[2] > 220
        }
    }

    private func populated(_ image: CGImage, dark: Bool) -> Bool {
        // Sample both halves of each axis. A rotated crop can leave an entire band black.
        var rgba = [UInt8](repeating: 0, count: 64 * 64 * 4)
        return rgba.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 64, height: 64, bitsPerComponent: 8,
                                          bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
            var empty = [0, 0, 0, 0]
            var bright = 0
            for i in 0..<4096 {
                let light = Int(buffer[i * 4]) + Int(buffer[i * 4 + 1]) + Int(buffer[i * 4 + 2])
                if light < 24 { empty[(i / 2048) * 2 + (i % 64) / 32] += 1 }
                if light > 630 { bright += 1 }
            }
            return empty.allSatisfy { $0 < 280 } && (dark ? bright < 900 : bright > 900)
        }
    }

    @MainActor private func checkTarget(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 5), file: file, line: line)
        XCTAssertTrue(element.frame.targetSized, file: file, line: line)
    }

    private struct Layout {
        let app, page, field, keys, tab, nav: CGRect

        var viewport: CGRect { page.visible(in: app, nav: nav, tab: tab, keys: keys) }

        var consistent: Bool {
            [app, page, field, keys, tab, nav].allSatisfy(\.usable) && app.width > app.height
                && app.encloses(page) && app.encloses(keys) && app.encloses(nav) && app.encloses(tab)
                && nav.maxY <= tab.minY && nav.maxY <= keys.minY
                && abs(keys.maxY - app.maxY) <= 1e-8 && abs(keys.width - app.width) <= 1e-8
                && nav.maxX > page.minX && nav.minX < page.maxX
                && tab.maxX > page.minX && tab.minX < page.maxX
        }

        func report(_ step: Int) {
            let coordinates = [app, page, field, keys, viewport].flatMap { [$0.minX, $0.minY, $0.width, $0.height] }
            guard (1...2).contains(step), coordinates.allSatisfy({ $0.isFinite && abs($0) <= 4096 }) else { return }
            let values = coordinates.map { String(Int($0.rounded())) }.joined(separator: ",")
            NSLog("%@", "RWRECT:6:\(step):" + values)
        }
    }

    private func assertGeometryBoundaries() {
        assertCaptureBoundaries()
        let third: CGFloat = 1.0 / 3
        let rounded: CGFloat = 253.0 / 3 - 121.0 / 3
        XCTAssertLessThan(rounded, 44)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: rounded, height: rounded).targetSized)
        XCTAssertFalse(CGRect(x: 0, y: 0, width: rounded, height: rounded - third).targetSized)
        let window = CGRect(x: 0, y: 0, width: 852, height: 393)
        let page = CGRect(x: 59, y: 32 + third, width: 734, height: 300)
        let nav = CGRect(x: 0, y: 0, width: 852, height: 44 + third)
        let tab = CGRect(x: 0, y: 340, width: 852, height: 53)
        let keys = CGRect(x: 0, y: 180 + third, width: 852, height: 213 - third)
        let edge = CGRect(x: 59, y: 136 + third, width: 44, height: 44)
        let clip = page.visible(in: window, nav: nav, tab: tab, keys: keys)
        XCTAssertTrue(clip.encloses(edge))
        XCTAssertTrue(edge.targetSized)
        XCTAssertFalse(clip.encloses(edge.offsetBy(dx: 0, dy: third)))
        XCTAssertFalse(clip.encloses(edge.offsetBy(dx: -third, dy: 0)))
        XCTAssertFalse(clip.encloses(edge.offsetBy(dx: 0, dy: -92 - third)))
        XCTAssertFalse(clip.encloses(edge.offsetBy(dx: 690 + third, dy: 0)))
        XCTAssertFalse(edge.insetBy(dx: third, dy: 0).targetSized)
        XCTAssertFalse(page.visible(in: window, nav: nav, tab: tab, keys: keys.offsetBy(dx: 0, dy: -92 - third)).usable)
        XCTAssertFalse(page.visible(in: window, nav: nav, tab: .null, keys: keys).usable)
        XCTAssertFalse(clip.encloses(CGRect(x: CGFloat.nan, y: 0, width: 44, height: 44)))
        XCTAssertFalse(clip.encloses(.zero))
        XCTAssertFalse(clip.encloses(edge.offsetBy(dx: -60, dy: 0)))
        XCTAssertFalse(clip.encloses(edge.offsetBy(dx: 0, dy: 1e-6)))
        XCTAssertFalse(page.visible(in: window, nav: nav, tab: tab, keys: keys.offsetBy(dx: 0, dy: 1)).usable)
        XCTAssertTrue(page.visible(in: window, nav: nav, tab: tab, keys: keys.offsetBy(dx: 0, dy: -92)).targetSized)
    }

    @MainActor private func settled(_ app: XCUIApplication, _ scroll: XCUIElement, _ field: XCUIElement,
                                     step: Int) -> Layout? {
        var last: Layout?
        let ready = stable {
            guard app.state == .runningForeground, self.traits(app, "dark-large-compact").exists,
                  app.tabBars.count == 1, app.navigationBars.count == 1, app.keyboards.count == 1,
                  app.tabBars.buttons["Private PM"].isSelected, app.scrollViews.matching(identifier: "pm-page").count == 1,
                  scroll.exists, field.exists else { return nil }
            let sample = Layout(app: app.frame, page: scroll.frame, field: field.frame, keys: app.keyboards.element.frame,
                                tab: app.tabBars.element.frame, nav: app.navigationBars.element.frame)
            last = sample
            guard sample.consistent, sample.viewport.encloses(sample.field), field.isHittable,
                  step == 1 ? field.value as? String == "Test" : field.isEnabled && sample.field.targetSized
            else { return nil }
            return [sample.app, sample.page, sample.field, sample.keys, sample.nav, sample.tab]
        }
        last?.report(step)
        return ready ? last : nil
    }

    @MainActor private func waitForWarning(_ error: XCUIElement, in app: XCUIApplication, attempt: Int) {
        XCTAssertTrue(stable(timeout: 5) {
            guard app.state == .runningForeground, error.exists, error.isHittable,
                  error.value as? String == "attempt-\(attempt)", error.label.contains("trusted HTTPS"),
                  app.keyboards.count == 1, app.navigationBars.count == 1,
                  app.scrollViews.matching(identifier: "page").count == 1 else { return nil }
            let frame = error.frame
            let keyboard = app.keyboards.element.frame
            let nav = app.navigationBars.element.frame
            let page = app.scrollViews.matching(identifier: "page").element.frame
            let window = app.frame
            guard page.visible(in: window, nav: nav, tab: nil, keys: keyboard).encloses(frame),
                  frame.maxY <= keyboard.minY + 1e-8 else { return nil }
            return [window, page, frame, keyboard, nav]
        }, "Fresh validation warning must settle above the open keyboard")
    }

    @MainActor func testVisualDarkAudiencesAndLandscapeTyping() throws {
        assertGeometryBoundaries()
        let app = paired(probe: 6)
        app.tabBars.buttons["Rooms"].tap()
        let room = app.buttons["room-room_demo"]
        checkTarget(room)
        room.tap()
        let shared = app.buttons["New task via Private PM"]
        XCTAssertTrue(shared.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(app.navigationBars["Demo Python"].exists)
        XCTAssertTrue(app.tabBars.buttons["Rooms"].isSelected)
        captureScreen("shared-dark", app: app, showing: shared, expected: "dark-large-regular")

        app.tabBars.buttons["Private PM"].tap()
        _ = activePage(app, tab: "Private PM", id: "pm-page")
        let portrait = app.descendants(matching: .any).matching(identifier: "composer").element
        XCTAssertTrue(portrait.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Private PM"].isSelected)
        captureScreen("private-dark", app: app, showing: portrait, expected: "dark-large-regular")

        XCUIDevice.shared.orientation = .landscapeLeft
        waitForShape(app, wide: true, expected: "dark-large-compact")
        let scroll = activePage(app, tab: "Private PM", id: "pm-page")
        let fields = scroll.descendants(matching: .any).matching(identifier: "composer")
        let buttons = scroll.buttons.matching(identifier: "Send to PM")
        XCTAssertTrue(until { fields.count == 1 && buttons.count == 1 })
        let field = fields.element
        reveal(field, in: app, scoped: scroll)
        field.tap()
        field.typeText("Test")
        let keys = app.keyboards.firstMatch
        XCTAssertTrue(keys.waitForExistence(timeout: 5))
        let typing = settled(app, scroll, field, step: 1)
        captureScreen("typing-wide", app: app, showing: field, expected: "dark-large-compact", input: "Test")
        let layout = try XCTUnwrap(typing)
        XCTAssertTrue(keys.exists && layout.consistent)
        let viewport = layout.viewport
        XCTAssertTrue(layout.app.encloses(viewport) && layout.page.encloses(viewport))
        XCTAssertTrue(viewport.targetSized)
        XCTAssertTrue(viewport.encloses(layout.field))
        XCTAssertLessThanOrEqual(layout.field.maxY, layout.keys.minY + 1e-8)
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(field.value as? String == "Test")
        let send = buttons.element
        reveal(send, in: app, scoped: scroll)
        checkTarget(send)
        XCTAssertTrue(send.isEnabled)
        let action = try XCTUnwrap(settled(app, scroll, send, step: 2))
        XCTAssertTrue(action.field.targetSized)
        XCTAssertTrue(action.consistent && action.viewport.targetSized && action.viewport.encloses(action.field))
        XCTAssertLessThanOrEqual(action.field.maxY, action.keys.minY + 1e-8)
        XCTAssertTrue(send.isHittable && send.isEnabled && keys.exists && field.value as? String == "Test")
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
        let stop = app.buttons["Stop · proposal pr_demo, revision 4"]
        let work = activePage(app, tab: "Work", id: "work-page")
        reveal(stop, in: app, scoped: work)
        XCTAssertEqual(work.buttons.matching(NSPredicate(format: "label == %@", "Stop · proposal pr_demo, revision 4")).count, 1)
        checkTarget(stop)
        captureScreen("work-light", app: app, showing: stop, expected: "light-large-regular")
        XCTAssertEqual(app.tabBars.buttons.allElementsBoundByIndex.map(\.label), ["Work", "Private PM", "Rooms", "Personal"])
        app.tabBars.buttons["Rooms"].tap()
        let room = app.buttons["room-room_demo"]
        checkTarget(room)
        room.tap()
        let shared = app.buttons["New task via Private PM"]
        checkTarget(shared)
        XCTAssertTrue(app.navigationBars["Demo Python"].exists)
        XCTAssertTrue(app.tabBars.buttons["Rooms"].isSelected)
        captureScreen("shared-light", app: app, showing: shared, expected: "light-large-regular")
        app.tabBars.buttons["Private PM"].tap()
        _ = activePage(app, tab: "Private PM", id: "pm-page")
        let field = app.descendants(matching: .any).matching(identifier: "composer").element
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Private PM"].isSelected)
        captureScreen("private-light", app: app, showing: field, expected: "light-large-regular")
        app.tabBars.buttons["Personal"].tap()
        checkTarget(app.buttons["checklist-itm_one"])
        app.tabBars.buttons["Work"].tap()
        _ = activePage(app, tab: "Work", id: "work-page")
        XCUIDevice.shared.orientation = .landscapeLeft
        waitForShape(app, wide: true, expected: "light-large-compact")
        let rotated = activePage(app, tab: "Work", id: "work-page")
        let actions = rotated.buttons.matching(NSPredicate(format: "label == %@", "Stop · proposal pr_demo, revision 4"))
        let wideStop = actions.element
        reveal(wideStop, in: app, scoped: rotated)
        XCTAssertEqual(actions.count, 1)
        checkTarget(wideStop)
        captureScreen("work-wide", app: app, showing: wideStop, expected: "light-large-compact")
    }

    @MainActor func testVisualLockedAtLargeType() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairedFixture", "-SlowOfflineRecovery", "-VisualFixture",
                               "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityMedium.rawValue]
        app.launch()
        waitForShape(app, expected: "light-ax1-regular")
        let warning = app.descendants(matching: .any)["access-warning"]
        XCTAssertTrue(warning.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertTrue(warning.label.contains("Host unreachable"))
        XCTAssertFalse(app.navigationBars.firstMatch.exists)
        captureScreen("locked-large", app: app, showing: warning, expected: "light-ax1-regular")
        let reset = app.buttons["Reset this phone"]
        reveal(reset, in: app)
        checkTarget(reset)
    }

    @MainActor func testVisualPairingErrorWithKeyboardAndCorrection() {
        let app = launch(extra: ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityMedium.rawValue], probe: 9)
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
        waitForWarning(error, in: app, attempt: 1)
        XCTAssertLessThan(error.frame.midY, keyboard.frame.minY)
        XCTAssertFalse(app.secureTextFields["invitation"].exists)
        captureScreen("address-large", app: app, showing: error, expected: "light-ax1-regular", input: "demo")
        reveal(review, in: app)
        review.tap()
        waitForWarning(error, in: app, attempt: 2)
        XCTAssertLessThanOrEqual(error.frame.maxY, keyboard.frame.minY + 1e-8)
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
