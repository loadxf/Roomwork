import Foundation
import XCTest
import UIKit
import ImageIO

private extension CGRect {
    var usable: Bool {
        !isInfinite && size.width > 0 && size.height > 0 &&
            minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite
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
        try await super.setUp()
        addTeardownBlock { @MainActor in
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            if app.state == .runningForeground { self.waitForShape(app) }
        }
        XCUIDevice.shared.orientation = .portrait
    }

    // Each predicate reads fresh accessibility state synchronously on the main actor.
    @MainActor private func until(_ condition: () -> Bool) -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        repeat {
            if condition() { return true }
        } while ContinuousClock.now < deadline
        return false
    }

    @MainActor private func waitForShape(_ app: XCUIApplication, wide: Bool = false) {
        XCTAssertTrue(until {
            guard app.state == .runningForeground else { return false }
            let frame = app.frame
            return frame.usable && (wide ? frame.width > frame.height : frame.height > frame.width)
        }, "Expected simulator orientation")
    }

    @MainActor private func traits(_ app: XCUIApplication, _ expected: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "fixture-traits-" + expected).firstMatch
    }

    @MainActor private func launch(extra: [String] = [], probe: Int? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairingFixture"] + extra
        if probe == 9 { app.launchArguments.append("-VisualFixture") }
        app.launch()
        let foreground = app.wait(for: .runningForeground, timeout: 15)
        let stage = foreground ? "" : observe(app, probe ?? (extra.isEmpty ? 3 : 4), "unpaired:foreground")
        XCTAssertTrue(foreground, "The pairing app must reach the foreground " + stage)
        let found = app.staticTexts["fixture"].waitForExistence(timeout: 8)
        let report = found ? "" : observe(app, probe ?? (extra.isEmpty ? 3 : 4), "unpaired:fixture")
        XCTAssertTrue(found, report)
        waitForShape(app)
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
            var visible = CGRect.zero
            if frame.usable, window.usable, keys?.usable ?? true {
                visible = frame.intersection(window)
                if let keys, keys.intersects(visible) {
                    visible.size.height = max(0, keys.minY - visible.minY)
                }
                if scoped != nil {
                    let bar = app.tabBars.firstMatch
                    let nav = app.navigationBars.firstMatch
                    if bar.exists && bar.frame.intersects(visible) {
                        visible.size.height = max(0, bar.frame.minY - visible.minY)
                    }
                    if nav.exists && nav.frame.intersects(visible) {
                        let top = nav.frame.maxY
                        visible.size.height = max(0, visible.maxY - top)
                        visible.origin.y = top
                    }
                }
                if !visible.usable || !frame.contains(visible) || !window.contains(visible) ||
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
                                   hittable: present && element.isHittable && (scoped == nil || visible.contains(element.frame)),
                                   swipes: swipes) {
            case .ready: return
            case .up: point(0.72).press(forDuration: 0.05, thenDragTo: point(0.27))
            case .down: point(0.27).press(forDuration: 0.05, thenDragTo: point(0.72))
            case .exhausted:
                XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 2)
                              && (scoped == nil || visible.contains(element.frame)), file: file, line: line)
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
        if probe != nil { app.launchArguments.append("-VisualFixture") }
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
        waitForShape(app)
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
        #if targetEnvironment(simulator)
        let wide = name.hasSuffix("-wide")
        let dark = name.hasSuffix("-dark") || name == "typing-wide"
        let expected = (dark ? "dark-" : "light-") + (name.hasSuffix("-large") ? "ax1-" : "large-")
            + (wide ? "compact" : "regular")
        let marker = traits(app, expected)
        let window = app.windows.element(boundBy: 0)
        let frame = app.frame
        let display = UIScreen.main.bounds.size

        @MainActor func owned() -> Bool {
            guard app.state == .runningForeground, marker.exists, app.windows.count == 1,
                  app.alerts.count == 0, app.sheets.count == 0, app.secureTextFields.count == 0,
                  frame.usable, frame.origin == .zero, frame == app.frame, window.frame == app.frame,
                  min(display.width, display.height) == min(frame.width, frame.height),
                  max(display.width, display.height) == max(frame.width, frame.height),
                  wide == (frame.width > frame.height), element.exists else { return false }
            if name == "typing-wide" || name == "address-large" {
                let input = name == "typing-wide" ? element : app.textFields["origin"]
                guard app.keyboards.count == 1, input.value as? String == (name == "typing-wide" ? "Test" : "demo"),
                      !app.keyboards.buttons["AutoFill"].exists else { return false }
            } else if app.keyboards.count != 0 { return false }
            return (name == "typing-wide" || (element.isHittable && frame.intersects(element.frame)))
                && app.state == .runningForeground
        }

        func missing(_ reason: String) {
            // Preserve subsequent interaction and geometry checks in this case.
            addTeardownBlock {
                self.continueAfterFailure = true
                XCTFail("Synthetic frame unavailable: " + name + " " + reason, file: file, line: line)
            }
        }
        guard marker.waitForExistence(timeout: 5) else { return missing("traits") }
        guard owned() else { return missing("ownership") }
        let image = XCUIScreen.main.screenshot().image
        guard owned(), let raw = image.cgImage else { return missing("ownership") }
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let scale = (pixels.width / frame.width).rounded()
        guard scale == 2 || scale == 3, pixels.width == frame.width * scale, pixels.height == frame.height * scale,
              raw.width * raw.height == Int(pixels.width * pixels.height) else { return missing("extent") }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let upright = UIGraphicsImageRenderer(size: pixels, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: pixels))
        }
        let encoded = NSMutableData()
        guard let bitmap = upright.cgImage, populated(bitmap, dark: dark),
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
        XCTAssertGreaterThanOrEqual(element.frame.width, 44, file: file, line: line)
        XCTAssertGreaterThanOrEqual(element.frame.height, 44, file: file, line: line)
    }

    private struct Layout: Equatable {
        let app: CGRect
        let page: CGRect
        let field: CGRect
        let keys: CGRect
        let tab: CGRect?
        let nav: CGRect?

        var viewport: CGRect {
            var area = page.intersection(app)
            guard area.usable else { return .zero }
            if let nav, nav.intersects(area) {
                let top = max(area.minY, nav.maxY)
                area.size.height = max(0, area.maxY - top)
                area.origin.y = top
            }
            var bottom = min(area.maxY, keys.minY)
            if let tab, tab.intersects(area) { bottom = min(bottom, tab.minY) }
            area.size.height = max(0, bottom - area.minY)
            return area
        }

        func report(_ step: Int) {
            let coordinates = [app, page, field, keys, viewport].flatMap { [$0.minX, $0.minY, $0.width, $0.height] }
            guard coordinates.allSatisfy({ $0.isFinite && abs($0) <= 4096 }) else { return }
            let values = coordinates.map { String(Int($0.rounded())) }.joined(separator: ",")
            NSLog("%@", "RWRECT:6:\(step):" + values)
        }
    }

    @MainActor private func settled(_ app: XCUIApplication, _ scroll: XCUIElement, _ field: XCUIElement,
                                     step: Int) -> Layout? {
        let keyboard = app.keyboards.firstMatch
        let bar = app.tabBars.firstMatch
        let navigation = app.navigationBars.firstMatch
        @MainActor func snapshot() -> Layout? {
            guard keyboard.exists, field.exists, scroll.exists else { return nil }
            let sample = Layout(app: app.frame, page: scroll.frame, field: field.frame, keys: keyboard.frame,
                                tab: bar.exists ? bar.frame : nil, nav: navigation.exists ? navigation.frame : nil)
            guard [sample.app, sample.page, sample.field, sample.keys].allSatisfy(\.usable),
                  sample.app.width > sample.app.height, sample.app.intersects(sample.keys) else { return nil }
            return sample
        }
        var previous: Layout?
        let stable = until {
            guard let sample = snapshot() else { previous = nil; return false }
            defer { previous = sample }
            return previous == sample
        }
        previous?.report(step)
        return stable ? previous : nil
    }

    @MainActor func testVisualDarkAudiencesAndLandscapeTyping() throws {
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
        let portrait = app.descendants(matching: .any).matching(identifier: "composer").firstMatch
        XCTAssertTrue(portrait.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Private PM"].isSelected)
        captureScreen("private-dark", app: app, showing: portrait)

        XCUIDevice.shared.orientation = .landscapeLeft
        waitForShape(app, wide: true)
        XCTAssertTrue(traits(app, "dark-large-compact").waitForExistence(timeout: 5))
        let pages = app.scrollViews.matching(identifier: "pm-page")
        XCTAssertTrue(until { pages.count == 1 })
        let scroll = pages.element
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
        captureScreen("typing-wide", app: app, showing: field)
        let layout = try XCTUnwrap(typing)
        XCTAssertTrue(keys.exists && layout.keys == keys.frame && layout.field == field.frame
                      && layout.page == scroll.frame && layout.app == app.frame)
        let viewport = layout.viewport
        XCTAssertTrue(layout.app.contains(viewport) && layout.page.contains(viewport))
        XCTAssertGreaterThanOrEqual(viewport.width, 44)
        XCTAssertGreaterThanOrEqual(viewport.height, 44)
        XCTAssertTrue(viewport.contains(layout.field))
        XCTAssertLessThanOrEqual(layout.field.maxY, layout.keys.minY)
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(field.value as? String == "Test")
        let send = buttons.element
        reveal(send, in: app, scoped: scroll)
        checkTarget(send)
        XCTAssertTrue(send.isEnabled)
        let action = try XCTUnwrap(settled(app, scroll, send, step: 2))
        XCTAssertGreaterThanOrEqual(action.field.width, 44)
        XCTAssertGreaterThanOrEqual(action.field.height, 44)
        XCTAssertTrue(action.viewport.contains(action.field))
        XCTAssertLessThanOrEqual(action.field.maxY, action.keys.minY)
        XCTAssertTrue(send.isHittable && keys.exists)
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
        let work = app.scrollViews.matching(identifier: "page").element
        reveal(stop, in: app, scoped: work)
        checkTarget(stop)
        captureScreen("work-light", app: app, showing: stop)
        XCTAssertEqual(app.tabBars.buttons.allElementsBoundByIndex.map(\.label), ["Work", "Private PM", "Rooms", "Personal"])
        app.tabBars.buttons["Rooms"].tap()
        let room = app.buttons["room-room_demo"]
        checkTarget(room)
        room.tap()
        let shared = app.buttons["New task via Private PM"]
        checkTarget(shared)
        XCTAssertTrue(app.navigationBars["Demo Python"].exists)
        captureScreen("shared-light", app: app, showing: shared)
        app.tabBars.buttons["Private PM"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "composer").firstMatch
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Private PM"].isSelected)
        captureScreen("private-light", app: app, showing: field)
        app.tabBars.buttons["Personal"].tap()
        checkTarget(app.buttons["checklist-itm_one"])
        app.tabBars.buttons["Work"].tap()
        XCUIDevice.shared.orientation = .landscapeLeft
        waitForShape(app, wide: true)
        XCTAssertTrue(traits(app, "light-large-compact").waitForExistence(timeout: 5))
        reveal(stop, in: app, scoped: work)
        checkTarget(stop)
        captureScreen("work-wide", app: app, showing: stop)
    }

    @MainActor func testVisualLockedAtLargeType() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-OfflinePairedFixture", "-SlowOfflineRecovery", "-VisualFixture",
                               "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityMedium.rawValue]
        app.launch()
        waitForShape(app)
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
        XCTAssertLessThan(error.frame.midY, keyboard.frame.minY)
        XCTAssertFalse(app.secureTextFields["invitation"].exists)
        captureScreen("address-large", app: app, showing: error)
        reveal(review, in: app)
        review.tap()
        XCTAssertTrue(error.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertLessThanOrEqual(error.frame.maxY, keyboard.frame.minY)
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
