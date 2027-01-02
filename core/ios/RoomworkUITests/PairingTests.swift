import Compression
import Foundation
import XCTest
import UIKit

private extension CGRect {
    var finiteBounds: Bool {
        !isInfinite && size.width >= 0 && size.height >= 0 &&
            minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite
    }

    var usable: Bool { finiteBounds && width > 0 && height > 0 }

    func sameBounds(_ other: CGRect) -> Bool {
        finiteBounds && other.finiteBounds && abs(minX - other.minX) <= 1e-8 && abs(minY - other.minY) <= 1e-8
            && abs(width - other.width) <= 1e-8 && abs(height - other.height) <= 1e-8
    }

    // 1e-8 pt covers subtraction and re-addition at @3x without admitting a physical pixel.
    func encloses(_ other: CGRect) -> Bool {
        usable && other.usable && minX <= other.minX + 1e-8 && minY <= other.minY + 1e-8
            && maxX + 1e-8 >= other.maxX && maxY + 1e-8 >= other.maxY
    }

    func matches(_ other: CGRect) -> Bool { encloses(other) && other.encloses(self) }

    // Restore the @3x grid when a snapshot rounds an edge. A physical pixel is 33 times this limit.
    var aligned: CGRect {
        guard finiteBounds else { return self }
        func snap(_ edge: CGFloat) -> CGFloat {
            let grid = (edge * 3).rounded() / 3
            return abs(edge - grid) <= 0.01 ? grid : edge
        }
        let x = snap(minX), y = snap(minY)
        return CGRect(x: x, y: y, width: snap(maxX) - x, height: snap(maxY) - y)
    }

    // J23 read one landscape keyboard twice: [75,238,724,162] live and [2,75,162,724] in its snapshot. The second is the
    // portrait panel's space, and this is the turn that landscapeLeft makes from there to the app's. Landscape right
    // would give [75,2,724,162]. A frame that does not fit the portrait panel has no turn.
    func turnedLeft(in app: CGRect) -> CGRect {
        let raw = aligned
        let panel = CGRect(x: 0, y: 0, width: app.height, height: app.width)
        guard app.usable, app.origin == .zero, app.width > app.height, panel.encloses(raw) else { return .null }
        return CGRect(x: raw.minY, y: panel.width - raw.maxX, width: raw.height, height: raw.width)
    }

    // A keyboard snapshot in the app's space. `left` says that the device is in landscapeLeft. A docked keyboard is
    // wider than the portrait panel, so at most one of the two readings can be docked. Every other frame stays as read.
    func keyboard(in app: CGRect, left: Bool) -> CGRect {
        guard left, !aligned.docked(in: app) else { return aligned }
        let turned = turnedLeft(in: app)
        return turned.docked(in: app) ? turned : aligned
    }

    var targetSized: Bool { usable && width + 1e-8 >= 44 && height + 1e-8 >= 44 }

    // Less than one physical pixel wide or high, and still neither a point nor a line. `aligned` can make it one.
    var sliver: Bool { usable && min(width, height) * 3 < 1 - 1e-8 }

    // A docked software keyboard can have symmetric side gutters and a small bottom gap. In portrait the
    // globe and dictation strip, about 75 pt on phones without a home button, is outside its frame.
    // KeyboardArea bounds what may be drawn there.
    func docked(in app: CGRect) -> Bool {
        dockingFailure(in: app) == nil
    }

    func dockingFailure(in app: CGRect) -> PairingTests.CaptureGuard? {
        guard app.encloses(self) else { return .keyEnclosure }
        let fraction: CGFloat = app.width > app.height ? 0.75 : 0.90
        guard app.maxY - maxY <= (app.width > app.height ? 8 : 75) + 1e-8 else { return .keyBottom }
        guard abs((minX - app.minX) - (app.maxX - maxX)) <= 2 else { return .keySymmetry }
        guard width >= fraction * app.width else { return .keyWidth }
        guard height >= max(120, 0.20 * app.height), height <= 0.65 * app.height else { return .keyHeight }
        return nil
    }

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

// The admitted simulator is an iPhone 17. The test runner has its own screen.
private enum Panel {
    static let scale: CGFloat = 3

    static func size(wide: Bool) -> CGSize {
        wide ? CGSize(width: 874, height: 402) : CGSize(width: 402, height: 874)
    }

    static func accepts(_ frame: CGRect, wide: Bool, pixels: CGSize) -> Bool {
        frame.usable && frame.origin == .zero && frame.size == size(wide: wide)
            && pixels.width == frame.width * scale && pixels.height == frame.height * scale
    }
}

private enum RevealStep: Int {
    case ready = 1, waitForHit, up, down, missing, invalid, oversized, horizontal, tooSmall, exhausted, stalled

    static func next(frame: CGRect?, viewport: CGRect, hittable: Bool, swipes: Int, limit: Int = 4,
                     previous: (CGRect, CGRect)? = nil, sending: Bool = false, fallback: Bool = false) -> Self {
        guard viewport.usable else { return .invalid }
        guard let frame else { return .missing }
        guard frame.finiteBounds, frame.width > 0 else { return .invalid }
        guard frame.width <= viewport.width + 1e-8, frame.height <= viewport.height + 1e-8 else { return .oversized }
        guard frame.minX >= viewport.minX - 1e-8, frame.maxX <= viewport.maxX + 1e-8 else { return .horizontal }
        if !sending && frame.height == 0 && frame.minY > viewport.minY + 1e-8
            && frame.maxY < viewport.maxY - 1e-8 { return .invalid }
        // AX can expose only the sliver at a clip edge. Discover vertically,
        // but never authorize an undersized Send, even if the sliver hits.
        let cropped = sending && !frame.targetSized
        if cropped && (frame.width + 1e-8 < 44 ||
                       (frame.minY > viewport.minY + 1e-8 && frame.maxY < viewport.maxY - 1e-8)) {
            return .tooSmall
        }
        let inside = viewport.encloses(frame) && !cropped
        if inside && (hittable || !fallback || sending) { return hittable ? .ready : .waitForHit }
        guard swipes < limit else { return .exhausted }
        if let previous, previous.0.sameBounds(frame), previous.1.matches(viewport) { return .stalled }
        if inside { return frame.minY - viewport.minY < viewport.maxY - frame.maxY ? .down : .up }
        return frame.minY <= viewport.minY + 1e-8 ? .down : .up
    }

    // Whether a drag brought a row closer. A page that only settles or bounces shifts it by a few points, and the shortest
    // lane shifts it by more than 20. A row cut at a clip edge shows its movement at its other edge.
    static func progressed(from before: (CGRect, CGRect), to frame: CGRect, in viewport: CGRect, down: Bool) -> Bool {
        guard before.1.matches(viewport) else { return true }
        let shifts = [frame.minY - before.0.minY, frame.maxY - before.0.maxY]
        return shifts.contains { (down ? $0 : -$0) >= 8 }
    }
}

private struct RevealPoll {
    struct Sample {
        let scroll, window, viewport: CGRect
        let target: CGRect?
        let hittable: Bool
        let step: RevealStep

        func matches(_ other: Self) -> Bool {
            guard scroll.matches(other.scroll), window.matches(other.window), viewport.matches(other.viewport),
                  hittable == other.hittable, step == other.step else { return false }
            switch (target, other.target) {
            case (nil, nil): return true
            case let (a?, b?): return a.sameBounds(b)
            default: return false
            }
        }
    }

    // Two equal samples have to fit. In J23 a reveal that looked once took about 2.7 s, some seven reads, so two looks
    // after a drag could not fit in two seconds.
    private let limit: Duration
    private var baseline: Sample?
    private var since = Duration.zero
    private(set) var covered = false

    init(limit: Duration = .seconds(2)) { self.limit = limit }

    mutating func observe(_ sample: Sample, afterDrag: Bool, elapsed: Duration) -> Bool {
        if sample.step == .invalid {
            baseline = nil
            covered = false
            return false
        }
        let unchanged = baseline?.matches(sample) == true
        // A late AX read can invalidate a settled hit wait, never finish one.
        if elapsed > limit {
            covered = covered && unchanged
            return false
        }
        covered = false
        // A control that is already there needs no second look. A first drag does, because the page may still be moving.
        if !afterDrag && sample.step == .ready { return true }
        guard unchanged else {
            baseline = sample
            since = elapsed
            return false
        }
        guard elapsed - since >= .milliseconds(225) else { return false }
        covered = sample.step == .waitForHit
        return !covered
    }
}

// Where a phone keyboard may draw: its own frame, and a strip for the globe and dictation buttons. J22
// recorded equal side gutters in landscape. Portrait assumes the strip is under the keys.
private struct KeyboardArea {
    let app, keys: CGRect
    // Whether the device is in landscapeLeft, the only orientation in which a tree may be in the panel's space.
    var left = false

    var strips: [CGRect] {
        guard app.width > app.height else {
            return [CGRect(x: app.minX, y: keys.maxY, width: app.width, height: app.maxY - keys.maxY)]
        }
        let height = app.maxY - keys.minY
        return [CGRect(x: app.minX, y: keys.minY, width: keys.minX - app.minX, height: height),
                CGRect(x: keys.maxX, y: keys.minY, width: app.maxX - keys.maxX, height: height)]
    }

    // Only the portrait gap needs the dock buttons to explain it. The gutters are part of the recorded layout.
    var needsDock: Bool { app.maxY - keys.maxY > 8 + 1e-8 }

    func inStrip(_ bounds: CGRect) -> Bool { strips.contains { $0.encloses(bounds) } }

    func allowsDock(_ bounds: CGRect) -> Bool { inStrip(bounds) && bounds.width <= 80 && bounds.height <= 80 }

    // From the top of the keys to the bottom of the screen, and as wide as it. The keyboard covers the page there.
    var band: CGRect { CGRect(x: app.minX, y: keys.minY, width: app.width, height: app.maxY - keys.minY) }

    // In landscape one container may join the buttons of both gutters. It is as wide as the screen and stays between
    // the top of the keys and the bottom of the screen.
    func joinsStrips(_ bounds: CGRect) -> Bool {
        app.width > app.height && band.encloses(bounds) && bounds.width + 1e-8 >= app.width
    }

    // J26 had blank things that begin above the keys and are as wide as the screen. Both typed frames and Send ended at a
    // container that went on to the end of the screen, from 44 pt above the keys in landscape and 17 pt in portrait. Case 4
    // ended at a scroll of 44 pt that held nothing and ended where the keys began. Nobody knows what such a place takes, so it
    // counts as covered (`covering`). It is no higher than a key may be.
    func overhangs(_ bounds: CGRect) -> Bool { rises(bounds) && bounds.maxY + 1e-8 >= app.maxY }

    func caps(_ bounds: CGRect) -> Bool { rises(bounds) && abs(bounds.maxY - keys.minY) <= 1e-8 }

    private func rises(_ bounds: CGRect) -> Bool {
        app.encloses(bounds) && bounds.width + 1e-8 >= app.width && bounds.minY + 1e-8 < keys.minY
            && bounds.minY + 1e-8 >= keys.minY - keys.height / 3
    }

    // Where a node that says nothing may be: as given and, in landscapeLeft, as turned. If only one of the two fits the
    // app, the node was read in that space. If both do, or neither does, nothing says which one is right.
    func readings(_ frame: CGRect) -> [CGRect] {
        let given = frame.aligned
        guard left, given.finiteBounds else { return [given] }
        let turned = CGRect(x: given.minY, y: app.height - given.maxX, width: given.height, height: given.width)
        let fitting = [given, turned].filter(app.encloses)
        return fitting.isEmpty ? [given, turned] : fitting
    }

    // Whether the keyboard covers all of these bounds, in any reading. What is beside the screen is not covered.
    func covers(_ frame: CGRect) -> Bool { readings(frame).allSatisfy(band.encloses) }

    // J25 ended both typed frames at a key without any size, at the keyboard's top left corner. It draws nothing and
    // takes no touch. It is a place and no frame, so `turnedLeft` has no answer for it. Nothing else here may be a place.
    func holdsPoint(_ frame: CGRect, turned: Bool) -> Bool {
        guard keys.usable, frame.finiteBounds, frame.width == 0, frame.height == 0 else { return false }
        let raw = frame.aligned.origin
        let place = turned ? CGPoint(x: raw.y, y: app.height - raw.x) : raw
        return keys.minX <= place.x + 1e-8 && place.x <= keys.maxX + 1e-8
            && keys.minY <= place.y + 1e-8 && place.y <= keys.maxY + 1e-8
    }

    // Whether a node beside the keys has a place at these bounds: around the keys, in a strip, or joining both strips.
    // No frame has one both as given and turned.
    func explains(_ bounds: CGRect) -> Bool { bounds.encloses(keys) || inStrip(bounds) || joinsStrips(bounds) }

    // The space bar takes about half a row, and a row is about a quarter of the keyboard.
    func allowsKey(_ bounds: CGRect) -> Bool {
        keys.encloses(bounds) && bounds.width <= 0.6 * keys.width && bounds.height <= keys.height / 3
    }

    // J25 had no key called "space" in landscape, and one key with a blank label or none. Only its place and its size can
    // show that such a key is the space bar: across the middle of the lowest row, and a quarter as wide as the keys.
    func allowsSpace(_ bounds: CGRect) -> Bool {
        app.width > app.height && allowsKey(bounds) && bounds.minX <= keys.midX && keys.midX <= bounds.maxX
            && bounds.width >= keys.width / 4 && bounds.height >= keys.height / 8 && bounds.midY >= keys.maxY - keys.height / 3
    }
}

// The globe and dictation buttons, in whatever part of an editing screen they are. A phone has one of each.
private struct Dock {
    static let globe: Set = ["next keyboard", "emoji", "globe"]
    static let dictation: Set = ["dictate", "dictation", "start dictation"]

    private(set) var count = 0
    // Those that lie beside the keys, where the portrait gap needs one.
    private(set) var beside = 0
    private var found = Set<Set<String>>()
    private var places = [CGRect]()

    static func role(_ label: String) -> Set<String>? { [globe, dictation].first { $0.contains(label.lowercased()) } }

    // A drag may find a button there whose name is neither. Two buttons have two places on the screen, whatever window and
    // whatever space each of them was read in. Edges that round into each other are no overlap. Each walk refuses a button of
    // less than a pixel by itself. It is refused here too, because such a place has nothing left after the inset and would
    // overlap no other.
    mutating func add(_ label: String, at bounds: CGRect, beside outside: Bool) -> Bool {
        count += 1
        beside += outside ? 1 : 0
        guard count <= 2, bounds.usable, !bounds.sliver,
              !places.contains(where: { $0.insetBy(dx: 0.01, dy: 0.01).intersects(bounds) }) else { return false }
        places.append(bounds)
        return Self.role(label).map { found.insert($0).inserted } != false
    }
}

private struct DragTrack {
    let x, top, bottom: CGFloat

    var length: CGFloat { bottom - top }

    var path: CGRect { CGRect(x: x - 3, y: top - 3, width: 6, height: bottom - top + 6) }

    func clearsKeyboard(_ keys: CGRect, in window: CGRect) -> Bool {
        keys.docked(in: window) && keys.minY > bottom + 3
    }

    static func padded(_ field: CGRect) -> CGRect {
        field.insetBy(dx: -10, dy: -max(10, (44 - field.height) / 2))
    }

    // Case 1 of J25 dragged once at an unreported place, and its row did not move. An ordinary reveal takes a lane
    // inside the page first (`interior`), and after a drag that moved nothing it keeps a target's width away from it.
    static func make(scroll: CGRect, viewport: CGRect, window: CGRect, editor: CGRect?, controls: [CGRect],
                     covered: RevealStep? = nil, interior: Bool = false, avoiding failed: CGFloat? = nil) -> Self? {
        guard scroll.encloses(viewport), window.encloses(viewport), window.width > 48, window.height > 48,
              controls.allSatisfy(\.finiteBounds), editor?.usable != false else { return nil }
        var area = viewport.intersection(window.insetBy(dx: 24, dy: 24))
        // The external inset is absent from the scroll snapshot. Only a covered
        // row uses the opposite half for its drag. Keep the full clip for proof.
        if let covered {
            guard covered == .up || covered == .down else { return nil }
            let half = CGRect(x: viewport.minX, y: covered == .down ? viewport.midY : viewport.minY,
                              width: viewport.width, height: viewport.height / 2)
            area = area.intersection(half)
        }
        let field = editor.map(padded)
        guard area.targetSized else { return nil }
        // Prefer the composer padding. A wider picker can cover that entire strip.
        var lanes = field.map { [$0.maxX + 8, $0.minX - 8] } ?? []
        if let field { lanes += [field.maxX + 24, field.minX - 24] }
        let inner = interior ? [area.midX, area.minX + area.width / 4, area.maxX - area.width / 4] : []
        lanes = inner + lanes + [area.maxX - 4, area.minX + 4, area.midX]
        let obstructions = controls.filter { $0.usable && $0.intersection(viewport).usable }
        let blocked = (obstructions + [field].compactMap { $0 }).map { $0.insetBy(dx: -3, dy: -3) }
        func longest(_ lanes: [CGFloat], in area: CGRect, from top: CGFloat, to bottom: CGFloat) -> Self? {
            var best: Self?
            for x in lanes where x - 3 >= area.minX && x + 3 <= area.maxX && failed.map({ abs(x - $0) >= 44 }) != false {
                var start = top
                let rows = blocked.filter { $0.minX <= x && x <= $0.maxX }.sorted { $0.minY < $1.minY }
                for row in rows where row.maxY >= top && row.minY <= bottom {
                    let end = min(bottom, row.minY - 1)
                    if end - start >= 32 && end - start > (best.map { $0.bottom - $0.top } ?? 0) {
                        best = Self(x: x, top: start, bottom: end)
                    }
                    start = max(start, row.maxY + 1)
                }
                if bottom - start >= 32 && bottom - start > (best.map { $0.bottom - $0.top } ?? 0) {
                    best = Self(x: x, top: start, bottom: bottom)
                    if start == top { return best }
                }
            }
            return best
        }
        let top = area.minY + 0.18 * area.height
        let bottom = area.minY + 0.82 * area.height
        // A lane near the side of the screen can be longer. It is worth that only if those inside are not half as long.
        if let lane = longest(inner, in: area, from: top, to: bottom), 2 * lane.length + 1e-8 >= bottom - top { return lane }
        let usual = longest(lanes, in: area, from: top, to: bottom)
        guard editor == nil, window.height > window.width, (usual?.length ?? 0) + 1e-8 < bottom - top else { return usual }
        // Rows of 220 pt can fill the middle of a portrait page and leave room only near its ends. A drag may then start
        // 28 pt from an end, though never within 64 pt of the screen's own edges.
        let inset = min(28, 0.18 * area.height)
        let (first, last) = (max(area.minY + inset, window.minY + 64), min(area.maxY - inset, window.maxY - 64))
        var found = longest(lanes, in: area, from: first, to: last)
        // Rows as wide as the page can also leave no room at all between them. Then only the page's own margin is free.
        if (found?.length ?? 0) < 64, let edge = longest([viewport.minX + 8], in: viewport, from: first, to: last),
           edge.length > found?.length ?? 0 { found = edge }
        // Near the ends of a short page there can also be less room than in the middle, or none.
        guard let found, found.length > usual?.length ?? 0 else { return usual }
        guard found.length > bottom - top else { return found }
        // No drag is longer than usual, and none starts further from the middle than it has to.
        let start = max(found.top, min(top, found.bottom - (bottom - top)))
        return Self(x: found.x, top: start, bottom: start + (bottom - top))
    }
}

@MainActor private func descendants(_ tree: XCUIElementSnapshot) -> [XCUIElementSnapshot]? {
    var nodes = tree.children
    var index = 0
    while index < nodes.count {
        guard nodes.count <= 2048 else { return nil }
        let children = nodes[index].children
        nodes.append(contentsOf: children)
        index += 1
    }
    return nodes
}

@MainActor private func isShallow(_ tree: XCUIElementSnapshot, limit: Int) -> Bool {
    var level = tree.children
    for _ in 0..<limit where !level.isEmpty { level = level.flatMap { $0.children } }
    return level.isEmpty
}

@MainActor private func holds(_ tree: XCUIElementSnapshot, _ match: (XCUIElementSnapshot) -> Bool) -> Bool {
    descendants(tree)?.contains(where: match) == true
}

// Whether two snapshots are of the same control, wherever each of them shows it.
@MainActor private func alike(_ one: XCUIElementSnapshot, _ other: XCUIElementSnapshot) -> Bool {
    one.elementType == other.elementType && one.identifier == other.identifier && one.label == other.label
}

// Whether the keys of this keyboard are read in the panel's space. The live keyboard proves the space of the keyboard
// itself, and what it holds may still have been read in the app's.
@MainActor private func turnsKeys(_ board: XCUIElementSnapshot, in area: KeyboardArea) -> Bool {
    area.left && !board.frame.aligned.matches(area.keys) && board.frame.turnedLeft(in: area.app).matches(area.keys)
        && !board.children.allSatisfy { $0.frame == .zero || area.keys.encloses($0.frame.aligned) }
}

// XCTest may give an element without a value either none or an empty string. Both say nothing.
private func unvalued(_ value: Any?) -> Bool { value == nil || (value as? String)?.isEmpty == true }

// Whether a node says nothing about itself apart from its label.
@MainActor private func unnamed(_ node: XCUIElementSnapshot) -> Bool {
    node.title.isEmpty && node.identifier.isEmpty && unvalued(node.placeholderValue) && unvalued(node.value)
}

// A bar that rests on the keys and says nothing, as in case 4 of J26. It is a container or a scroll with nothing but blank
// containers in it, and at most one scroll in all.
@MainActor private func isBar(_ node: XCUIElementSnapshot, in area: KeyboardArea) -> Bool {
    guard let inner = descendants(node), area.readings(node.frame).allSatisfy(area.caps) else { return false }
    let all = [node] + inner
    return all.filter { $0.elementType == .scrollView }.count <= 1 && all.allSatisfy { part in
        [.other, .scrollView].contains(part.elementType) && unnamed(part) && part.label.isEmpty && part.frame.finiteBounds
            && (!part.frame.usable || area.readings(part.frame).allSatisfy { place in
                area.readings(node.frame).allSatisfy { $0.encloses(place) }
            })
    }
}

// What an open keyboard covers: the keys, and above them what rests on them or reaches past them in any window without the
// page. No blank layer shows that it lets a touch through, so the free part of the page ends at the highest of them.
@MainActor private func covering(_ keys: CGRect, in roots: [XCUIElementSnapshot], app: CGRect, left: Bool) -> CGRect {
    guard keys.usable else { return keys }
    let area = KeyboardArea(app: app, keys: keys, left: left)
    let others = roots.filter { root in
        !holds(root) { $0.elementType == .scrollView && PageSearch.names.contains($0.identifier) }
    }
    let places = others.flatMap { descendants($0) ?? [] }.flatMap { area.readings($0.frame) }
    let top = places.filter { area.overhangs($0) || area.caps($0) }.map(\.minY).min() ?? keys.minY
    return CGRect(x: keys.minX, y: top, width: keys.width, height: keys.maxY - top)
}

// The time of one decision. No read begins after it, and the app's state and the device's orientation are reads as well. One
// that has begun can end later, and nothing here can stop it. So the time is asked once more before anything is accepted or
// dragged.
@MainActor private final class ReadClock {
    let deadline: ContinuousClock.Instant
    // Whether a read was due that has not begun.
    private(set) var cut = false

    init(_ deadline: ContinuousClock.Instant) { self.deadline = deadline }

    func read<Value>(_ value: () -> Value?) -> Value? {
        cut = cut || ContinuousClock.now >= deadline
        return cut ? nil : value()
    }
}

// How far a look at an ordinary page came. J24 told only the last of 17 looks, and of that one only that it ended early.
private enum LookEnd: Int, Error, CaseIterable {
    case whole = 0, noTree, largeTree, noPage, manyPages, noWindow, pageUnread, pageMoved, boardCount, boardUnread
    case boardShape, noViewport, rowUnread, rowTwice, rowElsewhere, barsTwice
}

// The page of this app that a tree shows, and the window around it. J24 ended case 4 on a tree without exactly one scroll.
// All 53 looks of J25 ended there on two: the named page, and one without a name that was in no field and no keyboard.
// What the second one was is not known. So each scroll beside the page has to show that it cannot be the page and cannot
// take its drag, before the page's name is asked for.
private struct PageSearch {
    // What else a query by the row's name could find.
    struct Namesake: Hashable {
        let type: XCUIElement.ElementType
        let identifier, label, title: String
    }

    struct Place {
        let app, window, page: XCUIElementSnapshot
        // Scrolls that passed as part of the page or under the keyboard, each with every place on the screen that it may
        // have. No drag may meet one.
        let extras: [(node: XCUIElementSnapshot, places: [CGRect])]

        // Why this row is not the one that a query found, or nil. The tree has to show it once, in the page and where the
        // query saw it. The query had one answer beside these others. Any other one could be its second.
        @MainActor func refusal(of row: XCUIElementSnapshot, others: [Namesake: Int]) -> LookEnd? {
            guard let all = descendants(app), let inner = descendants(page) else { return .largeTree }
            guard all.filter({ alike($0, row) }).count < 2 else { return .rowTwice }
            guard let twin = inner.first(where: { alike($0, row) }) else {
                return all.contains { alike($0, row) } ? .rowElsewhere : .rowUnread
            }
            guard !extras.contains(where: { holds($0.node) { alike($0, row) } }) else { return .rowElsewhere }
            guard twin.frame.aligned.sameBounds(row.frame.aligned) else { return .rowUnread }
            return namesakes(of: row).allSatisfy { $0.value <= others[$0.key] ?? 0 } ? nil : .rowTwice
        }

        // The nodes outside this row that answer to a name of it: those of its type by any of its names, and any other by
        // its identifier. A query compares a name with every text of a node. The row's own value is no name, because rows
        // of a list share it and it changes.
        @MainActor func namesakes(of row: XCUIElementSnapshot) -> [Namesake: Int] {
            let (all, names) = (descendants(app) ?? [], [row.identifier, row.label, row.title].filter { !$0.isEmpty })
            @MainActor func count(_ nodes: [XCUIElementSnapshot]) -> [Namesake: Int] {
                nodes.reduce(into: [:]) { counts, node in
                    let texts = [node.identifier, node.label, node.title, node.placeholderValue ?? "", node.value as? String ?? ""]
                    let asked = node.elementType == row.elementType ? names : [row.identifier].filter { !$0.isEmpty }
                    guard asked.contains(where: texts.contains) else { return }
                    counts[Namesake(type: node.elementType, identifier: node.identifier, label: node.label, title: node.title),
                           default: 0] += 1
                }
            }
            let own = all.first { alike($0, row) }.map { [$0] + (descendants($0) ?? []) } ?? []
            return count(all).merging(count(own)) { $0 - $1 }.filter { $0.value > 0 }
        }
    }

    // Why a scroll beside the page cannot be the page and cannot take its drag.
    private enum Role { case keyboard, bar, editor, part }

    private struct Scroll {
        let node: XCUIElementSnapshot
        let window: Int?
        // The scrolls around it, and the field or the keyboard that holds it.
        let outer: [Int]
        let holder: XCUIElementSnapshot?
    }

    static let names: Set = ["page", "work-page", "pm-page", "task-intake-page"]
    private static let fields: [XCUIElement.ElementType] = [.textField, .secureTextField, .searchField, .textView]
    private static let passive: [XCUIElement.ElementType] = [.other, .staticText, .image]
    private let app: XCUIElementSnapshot
    private let left: Bool
    private var windows = [XCUIElementSnapshot]()
    private var boards = [(node: XCUIElementSnapshot, window: Int?)]()
    private var scrolls = [Scroll]()
    private var bars = false
    // The scroll that spoke against the page.
    private var rival: Int?
    // Scrolls with a page's name, with none, with another name, in a field, in a keyboard.
    private(set) var counts = [0, 0, 0, 0, 0]

    @MainActor init(_ app: XCUIElementSnapshot, left: Bool) {
        (self.app, self.left) = (app, left)
        for root in app.children {
            if root.elementType == .window { windows.append(root) }
            visit(root, in: root.elementType == .window ? windows.count - 1 : nil, outer: [], holder: nil)
        }
    }

    @MainActor private mutating func visit(_ node: XCUIElementSnapshot, in window: Int?, outer: [Int],
                                           holder given: XCUIElementSnapshot?) {
        var (outer, holder) = (outer, given)
        switch node.elementType {
        case .textField, .secureTextField, .searchField, .textView: holder = given ?? node
        case .keyboard:
            holder = given ?? node
            boards.append((node, window))
        case .navigationBar, .tabBar: bars = true
        case .scrollView:
            let name = node.identifier
            let place = given.map { $0.elementType == .keyboard ? 4 : 3 }
            counts[place ?? (Self.names.contains(name) ? 0 : name.isEmpty ? 1 : 2)] += 1
            scrolls.append(Scroll(node: node, window: window, outer: outer, holder: given))
            outer.append(scrolls.count - 1)
        default: break
        }
        // Only a window of the app itself counts. What a window inside another one holds has no known place.
        for child in node.children {
            visit(child, in: child.elementType == .window ? nil : window, outer: outer, holder: holder)
        }
    }

    // The only page, if it is the one that the caller named. The locked screen has one scroll without a name, and no bars.
    // The page's own window comes first, because every other scroll is judged from there.
    @MainActor mutating func page(_ name: String?) -> Result<Place, LookEnd> {
        let named = scrolls.indices.filter { Self.names.contains(scrolls[$0].node.identifier) }
        let main = named.first ?? 0
        rival = scrolls.isEmpty ? nil : main
        if named.isEmpty {
            guard scrolls.count < 2 else { return .failure(.manyPages) }
            guard let only = scrolls.first, only.node.identifier.isEmpty, only.holder == nil, !bars else { return .failure(.noPage) }
        }
        let page = scrolls[main]
        guard let window = page.window, windows[window].frame.aligned.matches(app.frame.aligned) else { return .failure(.noWindow) }
        var once = Set<Role>()
        var extras = [(node: XCUIElementSnapshot, places: [CGRect])]()
        for index in scrolls.indices where index != main {
            // One field is edited at a time, so it has one scroll at most, and one bar rests on the keys.
            guard !named.contains(index), let (role, places) = self.role(of: index, beside: main),
                  ![.editor, .bar].contains(role) || once.insert(role).inserted else {
                rival = index
                return .failure(.manyPages)
            }
            extras.append((scrolls[index].node, places))
        }
        guard name == nil || page.node.identifier == name else { return .failure(.noPage) }
        rival = nil
        return .success(Place(app: app, window: windows[window], page: page.node, extras: extras))
    }

    // What a scroll is that leaves the page the only one that a drag above the keyboard can move, or nil. With one docked
    // keyboard it may be a part of that keyboard, which has one space for all of its keys, or lie under it in the same
    // window, or be the blank bar that rests on the keys in a window without the page. In the page's own window it may be
    // the text of a field of the page that is being edited, or a part of the page that shows and does nothing. That part may
    // still lie below the fold. Every other scroll is a rival, also one that seems to be nowhere on the screen. With the role
    // come the places that a drag has to avoid, in the app's space. The keyboard proves one space for all that it holds, and
    // the page for what lies in it, so each of those has one place. What lies under the keyboard in its window may have two.
    @MainActor private func role(of index: Int, beside main: Int) -> (Role, [CGRect])? {
        let (scroll, page, screen) = (scrolls[index], scrolls[main], app.frame.aligned)
        guard let inner = descendants(scroll.node), ([scroll.node] + inner).allSatisfy({ $0.frame.finiteBounds }),
              let window = scroll.window else { return nil }
        let keys = boards.count == 1 ? boards[0].node.frame.keyboard(in: screen, left: left) : .null
        let docked = keys.docked(in: screen)
        if docked {
            let area = KeyboardArea(app: screen, keys: keys, left: left)
            let turned = turnsKeys(boards[0].node, in: area)
            let inKeys = scroll.holder?.elementType == .keyboard
            @MainActor func places(_ node: XCUIElementSnapshot) -> [CGRect] {
                inKeys ? [turned ? node.frame.turnedLeft(in: screen) : node.frame.aligned] : area.readings(node.frame)
            }
            @MainActor func hides(_ node: XCUIElementSnapshot) -> Bool {
                inKeys ? places(node).allSatisfy(keys.encloses) : area.covers(node.frame)
            }
            // What has no area cannot be seen or touched, but a scroll without any is nowhere.
            if inKeys || window == boards[0].window, hides(scroll.node), inner.allSatisfy({ !$0.frame.usable || hides($0) }) {
                return (.keyboard, places(scroll.node))
            }
            // J26 gave this scroll's window as the third of three, and not which of them had the keyboard.
            if window != page.window, scroll.holder == nil, isBar(scroll.node, in: area) { return (.bar, places(scroll.node)) }
        }
        guard window == page.window else { return nil }
        let (own, around) = (scroll.node.frame.aligned, page.node.frame.aligned)
        if let holder = scroll.holder {
            return Self.fields.contains(holder.elementType) && scroll.outer.contains(main) && Self.edits(scroll.node, holder)
                ? (.editor, [own]) : nil
        }
        guard scroll.node.identifier.isEmpty else { return nil }
        if docked, holds(page.node, { Self.fields.contains($0.elementType) && Self.edits(scroll.node, $0) }) { return (.editor, [own]) }
        return scroll.outer.contains(main) && own.usable && around.minX <= own.minX + 1e-8 && own.maxX <= around.maxX + 1e-8
            && inner.allSatisfy { Self.passive.contains($0.elementType) } ? (.part, [own]) : nil
    }

    // The text of a field that is being edited can have a scroll of its own, no larger than what a drag avoids anyway.
    @MainActor static func edits(_ scroll: XCUIElementSnapshot, _ field: XCUIElementSnapshot) -> Bool {
        DragTrack.padded(field.frame.aligned).encloses(scroll.frame.aligned)
            && descendants(scroll)?.allSatisfy { passive.contains($0.elementType) && $0.frame.finiteBounds } == true
    }

    // The same page as a live query, which has no match as soon as there are two.
    @MainActor static func element(_ page: XCUIElementSnapshot, in app: XCUIApplication) -> XCUIElement {
        page.identifier.isEmpty ? app.scrollViews.element : app.scrollViews.matching(identifier: page.identifier).element
    }

    // The scroll that spoke against the page, in numbers: how many windows there are and which of them holds it, where it
    // is from the page, whose name it has, its bounds, and what it holds by kind.
    @MainActor var report: String {
        let main = scrolls.firstIndex { Self.names.contains($0.node.identifier) }
        let scroll = rival.map { scrolls[$0] }
        var spot = 0
        if let scroll, let main, rival != main {
            if let holder = scroll.holder { spot = holder.elementType == .keyboard ? 5 : 4 }
            else if scroll.window == nil { spot = 6 }
            else if scroll.window != scrolls[main].window { spot = 3 }
            else { spot = scroll.outer.contains(main) ? 1 : 2 }
        }
        let name = scroll.map { Self.names.contains($0.node.identifier) ? 1 : $0.node.identifier.isEmpty ? 2 : 3 } ?? 0
        let types = (scroll.flatMap { descendants($0.node) } ?? []).map { $0.elementType }
        let kinds = Self.passive.map { kind in types.filter { $0 == kind }.count }
        let (fields, inner) = (types.filter(Self.fields.contains).count, types.filter { $0 == .scrollView }.count)
        let held = kinds + [fields, types.count - kinds.reduce(0, +) - fields - inner, inner]
        let place = [windows.count, scroll?.window.map { $0 + 1 } ?? 0, spot, name].map { String(min($0, 99)) }
        let lists = [PairingTests.reported(scroll?.node.frame ?? .null), held.map { min($0, 99) }]
        return (place + lists.map { $0.map { String($0) }.joined(separator: ",") }).joined(separator: ":")
    }
}

// A typed frame shows one of two known screens. A type or an identifier alone says little about what sits under it, so
// the page, the bars and the mark are each expected once, in their place, with the names the app gives them.
private struct TypedHost {
    enum Part { case page, navigation, tabs, marker }

    let page, title, field, action, marker: String
    // Each button's label and symbol name.
    let tools, tabs: [String: String]
    let selected: String?

    static func screen(_ input: String, marker: String) -> Self? {
        switch input {
        case "Test":
            return Self(page: "pm-page", title: "Private PM", field: "composer", action: "Send to PM", marker: marker,
                        tools: ["Settings": "gearshape"],
                        tabs: ["Work": "tray.full", "Private PM": "lock.shield", "Rooms": "door.left.hand.open",
                               "Personal": "checklist"], selected: "Private PM")
        case "demo":
            return Self(page: "page", title: "Roomwork", field: "origin", action: "Review address", marker: marker,
                        tools: [:], tabs: [:], selected: nil)
        default: return nil
        }
    }

    var parts: Set<Part> { tabs.isEmpty ? [.page, .navigation, .marker] : [.page, .navigation, .tabs, .marker] }

    @MainActor func part(_ node: XCUIElementSnapshot) -> Part? {
        if node.identifier == marker { return .marker }
        switch node.elementType {
        case .navigationBar: return .navigation
        case .tabBar: return .tabs
        case .scrollView: return node.identifier == page ? .page : nil
        default: return nil
        }
    }

    // The bounds of the first node that this screen does not explain, or nil when the whole part is its own.
    @MainActor func stray(_ part: Part, _ node: XCUIElementSnapshot, app: CGRect) -> CGRect? {
        let bounds = node.frame.aligned
        let centred = abs((bounds.minX - app.minX) - (app.maxX - bounds.maxX)) <= 2
        switch part {
        case .page: return strayContent(node)
        // J22 recorded a navigation bar that ends at 78 pt in landscape. A portrait one starts below the status area.
        case .navigation:
            guard centred, bounds.width >= 0.75 * app.width,
                  bounds.maxY <= app.minY + (app.width > app.height ? 100 : 140) else { return node.frame }
            return strayName(node, own: [title], text: title, buttons: tools)
        case .tabs:
            guard !tabs.isEmpty, centred, bounds.minY >= app.maxY - 100 else { return node.frame }
            return strayName(node, own: ["Tab Bar"], text: nil, buttons: tabs)
        case .marker:
            let square = abs(bounds.width - 4) <= 1e-8 && abs(bounds.height - 4) <= 1e-8
            return node.elementType == .other && node.children.isEmpty && square && node.label == "Offline display"
                && Self.answers(node, to: [marker, "Offline display"])
                && bounds.midX < app.midX && bounds.midY < app.midY ? nil : node.frame
        }
    }

    // Rows may lie beyond the viewport, so their place only has to be finite.
    @MainActor private func strayContent(_ page: XCUIElementSnapshot) -> CGRect? {
        let kinds: Set<XCUIElement.ElementType> = [.other, .staticText, .image, .button, .segmentedControl, .textField,
                                                   .textView, .activityIndicator, .progressIndicator]
        guard let inner = descendants(page) else { return page.frame }
        let fields = inner.filter { $0.identifier == field }
        @MainActor func edits(_ node: XCUIElementSnapshot) -> Bool {
            node.elementType == .scrollView && Self.answers(node, to: []) && fields.count == 1 && PageSearch.edits(node, fields[0])
        }
        if let stray = inner.first(where: { !kinds.contains($0.elementType) && !edits($0) || !$0.frame.finiteBounds }) {
            return stray.frame
        }
        // One field, and so one editor, as in `PageSearch`.
        let editors = inner.filter(edits)
        guard editors.count < 2 else { return editors[1].frame }
        let actions = inner.filter { $0.elementType == .button && $0.label == action }
        return fields.count == 1 && actions.count == 1 ? nil : page.frame
    }

    // Every name in a bar must be one the app puts there. An unnamed glyph is fine inside its button, nowhere else.
    @MainActor private func strayName(_ bar: XCUIElementSnapshot, own: Set<String>, text: String?,
                                      buttons: [String: String]) -> CGRect? {
        var missing = Set(buttons.keys)
        var fault = bar.frame
        @MainActor func visit(_ node: XCUIElementSnapshot, within parent: CGRect, button: String?) -> Bool {
            fault = node.frame
            let bounds = node.frame.aligned
            guard node.frame.finiteBounds, parent.encloses(bounds) else { return false }
            if let button, let symbol = buttons[button] {
                // The system may describe a symbol in its own words.
                if node.elementType == .image && node.identifier == symbol { return node.children.isEmpty }
                return [.image, .staticText, .other].contains(node.elementType) && Self.answers(node, to: [button, symbol])
                    && node.children.allSatisfy { visit($0, within: bounds, button: button) }
            }
            switch node.elementType {
            case .button:
                guard let symbol = buttons[node.label], missing.remove(node.label) != nil,
                      Self.answers(node, to: [node.label, symbol]), node.isSelected == (node.label == selected)
                else { return false }
                return node.children.allSatisfy { visit($0, within: bounds, button: node.label) }
            case .staticText: return node.children.isEmpty && node.label == text && Self.answers(node, to: own)
            case .other:
                return !node.children.isEmpty && Self.answers(node, to: [])
                    && node.children.allSatisfy { visit($0, within: bounds, button: nil) }
            default: return false
            }
        }
        guard Self.answers(bar, to: own),
              bar.children.allSatisfy({ visit($0, within: bar.frame.aligned, button: nil) }) else { return fault }
        return missing.isEmpty ? nil : bar.frame
    }

    // A selected control may report its state as a value.
    @MainActor private static func answers(_ node: XCUIElementSnapshot, to names: Set<String>) -> Bool {
        ["", "0", "1"].contains(node.value.map { "\($0)" } ?? "") && (node.placeholderValue ?? "").isEmpty
            && [node.identifier, node.label, node.title].allSatisfy { $0.isEmpty || names.contains($0) }
    }
}

final class PairingTests: XCTestCase {
    private var caseStart = 0.0
    private var revealTime = 0.0
    private var captureTime = 0.0
    private var recorded = false
    private var walk: String?

    private var caseNumber: Int? {
        let cases = [
            "testEmptyWorkActionsUseExistingTabsAtAccessibilitySize",
            "testOfflinePairedPhoneShowsAuthorizedWorkAndPersonalInDarkMode",
            "testRejectsCleartextBeforeCollectingAnInvitation",
            "testReviewShowsScopeAndChangingOriginDiscardsCode",
            "testSlowOfflineLockedRecoveryKeepsResetConfirmationAndEntersPairView",
            "testVisualDarkAudiencesAndLandscapeTyping",
            "testVisualLightTabsAndWorkTargets",
            "testVisualLockedAtLargeType",
            "testVisualPairingErrorWithKeyboardAndCorrection",
        ]
        return cases.firstIndex { name.contains($0) }.map { $0 + 1 }
    }

    private func reportTime() {
        let elapsed = ProcessInfo.processInfo.systemUptime - caseStart
        guard let index = caseNumber, elapsed >= 0, elapsed <= 1470, revealTime >= 0, captureTime >= 0,
              revealTime + captureTime <= elapsed else { return }
        let times = [elapsed, revealTime, captureTime].map { String(Int($0 * 1000)) }
        NSLog("%@", "RWTIME:\(index):" + times.joined(separator: ":"))
    }

    @MainActor override func setUp() async throws {
        caseStart = ProcessInfo.processInfo.systemUptime
        revealTime = 0
        captureTime = 0
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor override func tearDown() async throws {
        reportTime()
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        if app.state == .runningForeground { waitForShape(app) }
    }

    // The waiter pumps the main run loop. Only its main-loop timer reads XCTest state.
    @MainActor private func until(timeout: TimeInterval = 8, deadline: ContinuousClock.Instant? = nil,
                                  _ condition: @escaping @MainActor () -> Bool) -> Bool {
        if let deadline, ContinuousClock.now >= deadline { return false }
        if condition() { return true }
        let ready = XCTestExpectation(description: "Fixture condition")
        let timer = Timer(timeInterval: 0.075, repeats: true) { timer in
            MainActor.assumeIsolated {
                if let deadline, ContinuousClock.now >= deadline {
                    timer.invalidate()
                    return
                }
                if condition() {
                    timer.invalidate()
                    ready.fulfill()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        var remaining = timeout
        if let deadline {
            let parts = ContinuousClock.now.duration(to: deadline).components
            remaining = min(timeout, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
            guard remaining > 0 else { return false }
        }
        return XCTWaiter.wait(for: [ready], timeout: remaining) == .completed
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
        // Case 1 of J26 spent the ten seconds of its first decision on one look, and later looks at other pages took about
        // 0.6 s. So the first tree and the first hit on a new screen are asked for here, where no decision waits for them.
        // Nothing uses these answers.
        if let expected { _ = (try? app.snapshot(), traits(app, expected).isHittable) }
    }

    // An element can leave between two reads. A property read then records an XCTest failure, which nothing can take
    // back. A snapshot throws instead, for no match and for several, so a wait can read again.
    @MainActor private func seen(_ element: XCUIElement, as type: XCUIElement.ElementType) -> CGRect? {
        guard let tree = try? element.snapshot(), tree.elementType == type else { return nil }
        return tree.frame.aligned
    }

    // Send and a typed frame need a live property as well. If the element leaves just before it, or a second one comes,
    // XCTest records the failure and the case goes on to log its reason code. The value is then missing.
    @MainActor private func live<Value>(_ property: () -> Value) -> Value? {
        let previous = continueAfterFailure
        let failures = testRun?.totalFailureCount
        continueAfterFailure = true
        defer { continueAfterFailure = previous }
        let value = property()
        guard testRun?.totalFailureCount == failures else {
            recorded = true
            return nil
        }
        return value
    }

    // A missing rectangle is never zero.
    @MainActor private func liveFrame(_ element: XCUIElement) -> CGRect { live { element.frame.aligned } ?? .null }

    // One event is one failure. XCTest has already recorded the loss that `live` met.
    private func failOnce(_ message: String, file: StaticString, line: UInt) {
        if recorded { recorded = false } else { XCTFail(message, file: file, line: line) }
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

    private enum SendFailure: Int, Error {
        case container = 1, missing = 2, ambiguous = 3, identity = 4, keyboard = 5
        case invalid = 6, oversized = 7, horizontal = 8, stalled = 9, noTrack = 10
        case notHittable = 11, exhausted = 12, unsettled = 13, layout = 14
        case disabled = 15, tooSmall = 16, draft = 17
        case noSnapshot = 18, staleGeometry = 19, invalidControl = 20, unsafeState = 21
        case windowIdentity = 22, readDeadline = 23
        case noPage = 24, manyPages = 25, pageHost = 26

        // What a tree without one page in one window means for the reveal, if it stays that way.
        init?(_ end: LookEnd) {
            switch end {
            case .noPage: self = .noPage
            case .manyPages: self = .manyPages
            case .noWindow: self = .pageHost
            default: return nil
            }
        }

        static func scope(_ count: Int, absent: Self = .missing) -> Self? {
            count == 1 ? nil : (count == 0 ? absent : .ambiguous)
        }

        static func motion(first: CGRect, current: CGRect, expected: CGRect, keyboard: CGRect?) -> Self? {
            guard let keyboard, expected.matches(keyboard) else { return .keyboard }
            guard current.finiteBounds, current.width > 0 else { return .invalid }
            guard abs(first.minX - current.minX) <= 1, abs(first.width - current.width) <= 1 else { return .identity }
            return nil
        }
    }

    private struct SendPoll {
        enum Decision: Equatable {
            case waiting, decide, refuse(SendFailure)
        }

        private var baseline: Layout?
        private var since: ContinuousClock.Instant?

        mutating func observe(_ sample: Layout, step: RevealStep, swipes: Int,
                              now: ContinuousClock.Instant, deadline: ContinuousClock.Instant) -> Decision {
            if step == .waitForHit {
                baseline = nil
                return now < deadline ? .waiting : .refuse(.notHittable)
            }
            guard now < deadline else { return .refuse(.readDeadline) }
            if swipes == 0 && step != .ready { return .decide }
            guard let prior = baseline, prior.matches(sample), let since else {
                baseline = sample
                self.since = now
                return .waiting
            }
            return since.duration(to: now) >= .milliseconds(225) ? .decide : .waiting
        }
    }

    @MainActor private final class SendProbe {
        let initial: Layout
        weak var test: PairingTests?
        var swipes = 0
        var accepted: Layout?
        var diagnostic: Layout?
        var first: CGRect?
        var end: CGRect?
        var last: Layout?
        var content = [XCUIElementSnapshot]()
        var roots = [XCUIElementSnapshot]()
        var fault: String?
        // The window that holds neither the page nor the keyboard, and whether a live hit of this decision went through it.
        var layer: Int?
        var pierced = false
        // The one control whose live hit this decision stands on. Only that one can answer again at the end.
        var asked: XCUIElementQuery?
        var present = false
        var hittable = false
        var enabled = false
        var keyboard = false
        var left = false
        // Where the composer was in the last tree.
        var composer = CGRect.null
        var clock = ReadClock(ContinuousClock.now)

        init(_ initial: Layout) { self.initial = initial }

        // The same Send once more, after it was accepted. That is a decision with two seconds of its own.
        func read(_ app: XCUIApplication, _ scroll: XCUIElement, _ send: XCUIElement) -> SendFailure? {
            clock = ReadClock(ContinuousClock.now.advanced(by: .seconds(2)))
            return confirm(app, scroll, pressing: false)
        }

        // A live hit of the one Send or composer of this page. With none or a second one there is no answer, and the next
        // tree says which of the two it was.
        private func hit(_ query: XCUIElementQuery, in app: XCUIApplication) -> Result<Bool, SendFailure> {
            asked = query
            if let test, let answer = clock.read({ test.live { query.element.isHittable } }) { return .success(answer) }
            return .failure(clock.cut ? .readDeadline : scan(app) ?? .staleGeometry)
        }

        // The same control once more, after all that the last tree shows was judged. The first hit is older than that tree,
        // and a window that takes every touch can look there like one that takes none. Nothing is read between this answer
        // and the press or the acceptance. It says nothing of any other place, or of what comes into the tree after that.
        func again(_ app: XCUIApplication) -> SendFailure? {
            guard let asked else { return nil }
            switch hit(asked, in: app) {
            case .success(let answer):
                (pierced, hittable) = (pierced && answer, hittable && answer)
                return nil
            case .failure(let reason): return reason
            }
        }

        // The live reads that a decision needs, and then one more tree, which has to show what was judged. A gesture
        // resolves against live frames, so these must agree with both trees. `hittable` and `pierced` are answers of this
        // call alone. A hit says that the middle of one control took a touch at one moment. It does not say so of any other
        // place or any later moment, and a window that draws over the page can let it through. So without a drag, too, the
        // windows of the last tree have to be the ones that a drag would need. Before a drag the lane is judged first, and
        // then `track` asks for the last hit.
        func confirm(_ app: XCUIApplication, _ scroll: XCUIElement, pressing: Bool) -> SendFailure? {
            (pierced, hittable, asked) = (false, false, nil)
            guard let sample = last, let test else { return .unsafeState }
            let (window, field) = (layer, composer)
            func refusal(_ reason: SendFailure) -> SendFailure { clock.cut ? .readDeadline : reason }
            func clear(_ rect: CGRect) -> Bool { rect.usable && sample.viewport.contains(CGPoint(x: rect.midX, y: rect.midY)) }
            guard clock.read({ app.state }) == .runningForeground else { return refusal(.unsafeState) }
            let sends = scroll.buttons.matching(identifier: "Send to PM")
            if !pressing {
                switch hit(sends, in: app) {
                case .success(let answer): hittable = answer
                case .failure(let reason): return reason
                }
                guard hittable else { return .notHittable }
            }
            // A snapshot of the keyboard alone would be one read more. The last tree shows it again, and refuses a second.
            guard let keys = clock.read({ test.liveFrame(app.keyboards.element) }), sample.keys.matches(keys)
            else { return refusal(.keyboard) }
            guard let screen = clock.read({ test.liveFrame(app) }), sample.app.matches(screen),
                  let page = clock.read({ test.liveFrame(scroll) }), sample.page.matches(page) else { return refusal(.staleGeometry) }
            if let window {
                // A blank window over the app cannot say whether it takes a touch. What lies under it can. The window still
                // has to fill the app. Before a drag the composer answers, or Send once the composer has left the view.
                guard let frame = clock.read({ test.liveFrame(app.windows.element(boundBy: window)) }), sample.app.matches(frame)
                else { return refusal(.staleGeometry) }
                let fields = scroll.descendants(matching: .any).matching(identifier: "composer")
                if pressing, clear(field) || clear(sample.field) {
                    switch hit(clear(field) ? fields : sends, in: app) {
                    case .success(let answer): pierced = answer
                    case .failure(let reason): return reason
                    }
                    hittable = pierced && !clear(field)
                }
            }
            if let reason = scan(app) { return reason }
            guard last?.matches(sample) == true, layer == window else { return .staleGeometry }
            // Send's own place is part of the sample. A composer that answered has to be where it was as well.
            if pressing, asked != nil, clear(field), !composer.matches(field) { return .staleGeometry }
            if !pressing {
                guard test.sendOwnership(roots, sample: sample, lane: nil, left: left, pierced: hittable) else {
                    fault = test.laneReport(roots, lane: nil)
                    return .windowIdentity
                }
                if let reason = again(app) { return reason }
                guard hittable else { return .notHittable }
            }
            return ContinuousClock.now >= clock.deadline ? .readDeadline : nil
        }

        // A later read may have been cut short, and then it has left nothing. A covered Send is reported as it was in the
        // tree before the live hit that did not reach it.
        func recall(_ denied: Layout) {
            (present, hittable, enabled, keyboard) = (true, false, true, true)
            end = denied.field
        }

        // One tree serves each look. Separate queries need dozens of accessibility round trips, so they cannot repeat
        // inside the two-second wait.
        func scan(_ app: XCUIApplication) -> SendFailure? {
            accepted = nil
            last = nil
            end = nil
            content = []
            roots = []
            fault = nil
            layer = nil
            composer = .null
            present = false
            enabled = false
            keyboard = false
            left = clock.read({ XCUIDevice.shared.orientation }) == .landscapeLeft
            guard let tree = clock.read({ try? app.snapshot() }), let nodes = descendants(tree)
            else { return clock.cut ? .readDeadline : .noSnapshot }
            func only(_ type: XCUIElement.ElementType) -> XCUIElementSnapshot? {
                let found = nodes.filter { $0.elementType == type }
                return found.count == 1 ? found[0] : nil
            }
            let board = only(.keyboard)
            keyboard = board != nil
            let pages = nodes.filter(PairingTests.privatePage)
            if let reason = SendFailure.scope(pages.count, absent: .container) { return reason }
            guard let inner = descendants(pages[0]) else { return .noSnapshot }
            let actions = inner.filter { $0.elementType == .button && $0.label == "Send to PM" }
            let fields = inner.filter { $0.identifier == "composer" }
            present = !actions.isEmpty
            if let reason = SendFailure.scope(actions.count) { return reason }
            enabled = actions[0].isEnabled
            let target = actions[0].frame.aligned
            end = target
            if first == nil && target.finiteBounds && target.width > 0 { first = target }
            guard let board else { return .keyboard }
            guard let tab = only(.tabBar), let nav = only(.navigationBar) else { return .container }
            guard let host = tree.children.first(where: { $0.elementType == .window && holds($0, PairingTests.privatePage) })
            else {
                test?.blocker = nil
                fault = test?.laneReport(tree.children, lane: nil)
                test?.tellWindows(tree.children.filter { $0.elementType == .window }.map {
                    PairingTests.role(of: $0, page: PairingTests.privatePage)
                })
                return .windowIdentity
            }
            let screen = host.frame.aligned
            let cover = covering(board.frame.keyboard(in: screen, left: left), in: tree.children, app: screen, left: left)
            let sample = Layout(app: host.frame, page: pages[0].frame, field: target, keys: board.frame,
                                tab: tab.frame, nav: nav.frame, left: left, cover: cover)
            if target.finiteBounds && target.width > 0 && sample.containerMeasured { diagnostic = sample }
            guard target.finiteBounds, target.width > 0 else { return .invalid }
            guard initial.keys.matches(sample.keys) else { return .keyboard }
            let active = descendants(tab)?.contains { $0.elementType == .button && $0.label == "Private PM" && $0.isSelected }
            guard sample.containerConsistent, active == true,
                  nodes.filter({ $0.identifier == "fixture-traits-dark-large-compact" }).count == 1
            else { return .layout }
            guard clock.read({ app.state }) == .runningForeground else { return clock.cut ? .readDeadline : .layout }
            let forbidden: [XCUIElement.ElementType] = [.alert, .sheet, .popover, .menu, .secureTextField, .webView]
            guard pages[0].isEnabled, !nodes.contains(where: { forbidden.contains($0.elementType) }) else { return .unsafeState }
            if let reason = SendFailure.scope(fields.count) { return reason }
            guard fields[0].label == "Message PM privately" else { return .identity }
            guard fields[0].value as? String == "Test" else { return .draft }
            guard enabled else { return .disabled }
            content = inner
            composer = fields[0].frame.aligned
            roots = tree.children
            let windows = roots.filter { $0.elementType == .window }.map { PairingTests.role(of: $0, page: PairingTests.privatePage) }
            layer = windows.firstIndex(of: .other)
            last = sample
            return nil
        }

        static func emit(_ reason: SendFailure, swipes: Int, flags: [Bool], first: CGRect?, end: CGRect?) {
            func bounds(_ rect: CGRect?) -> [Int] {
                guard let rect, rect.finiteBounds, rect.width > 0, abs(rect.minY) <= 4096, abs(rect.maxY) <= 4096 else { return [-4097, -4097] }
                return [Int(rect.minY.rounded()), Int(rect.maxY.rounded())]
            }
            let bits = flags.map { $0 ? "1" : "0" }.joined()
            let values = (bounds(first) + bounds(end)).map { String($0) }.joined(separator: ",")
            NSLog("%@", "RWSEND:6:\(reason.rawValue):\(swipes):\(bits):" + values)
        }

        func report(_ reason: SendFailure) {
            Self.emit(reason, swipes: swipes, flags: [present, hittable, enabled, keyboard], first: first, end: end)
            if reason == .windowIdentity, let fault {
                NSLog("%@", "RWLANE:6:" + fault)
                if let windows = test?.windowReport { NSLog("%@", "RWROOT:6:0:" + windows) }
            }
            diagnostic?.report(2)
        }
    }

    @MainActor private static func privatePage(_ node: XCUIElementSnapshot) -> Bool {
        node.elementType == .scrollView && node.identifier == "pm-page"
    }

    // The guards that share reason 22. J24 gave that number alone, for a page that its first tree had accepted.
    private enum LaneGuard: Int {
        // No window around the page, windows that are not one page, one keyboard and at most one more, a lane that reaches
        // the keyboard, a page window of another size, what the keyboard's own window holds, what a keyboard in the page's
        // window holds.
        case host = 1, windows, keyboard, page, board, beside
        // A keyboard inside the page, a node without bounds, and a node across the lane as read or as turned.
        case nested, bounds, raw, turned
        // What the third window holds, and a third window that no live hit went through.
        case layer, hit
    }

    // What a window of an editing screen is for. J25 had three such windows while the composer was edited. The third held
    // neither the page nor a keyboard, had no name and filled the app. J25 did not say what was in it. A window with too
    // many nodes to read may hold anything, so it is none of the others.
    private enum WindowRole: Int { case page = 1, keyboard, both, other, several, unread }

    @MainActor private static func role(of window: XCUIElementSnapshot, page: @MainActor (XCUIElementSnapshot) -> Bool) -> WindowRole {
        guard let nodes = descendants(window) else { return .unread }
        let boards = nodes.filter { $0.elementType == .keyboard }.count
        switch (nodes.filter { page($0) }.count, boards) {
        case (1, 0): return .page
        case (0, 1): return .keyboard
        case (1, 1): return .both
        case (0, 0): return .other
        default: return .several
        }
    }

    // One page, one keyboard, and at most one window that has neither. A window inside another one has no known place, and
    // a blank window is worse if there can be one more that is not counted here.
    @MainActor private static func isEditing(_ roots: [XCUIElementSnapshot], _ roles: [WindowRole]) -> Bool {
        let others = roles.filter { $0 == .other }.count
        let direct = !roots.contains { root in holds(root) { $0.elementType == .window } }
        return !roles.contains(.several) && !roles.contains(.unread) && roles.filter { $0 == .page || $0 == .both }.count == 1
            && roles.filter { $0 == .keyboard || $0 == .both }.count == 1 && others <= 1 && (others == 0 || direct)
    }

    // The windows of the last refusal: how many, the roles of the first four, which one was at fault, its first node that
    // was, and that node's bounds.
    private var windowReport: String?

    @MainActor private func tellWindows(_ roles: [WindowRole], at index: Int = 0, frame: CGRect = .null) {
        let first = (roles.prefix(4).map(\.rawValue) + [0, 0, 0, 0]).prefix(4).map { String($0) }.joined()
        let node = index > 0 ? walk : nil
        windowReport = "\(min(roles.count, 99)):\(first):\(min(index, 99)):"
            + (node ?? walkReport(nil, nil, depth: 0, turned: false, counts: [0, 0, 0])) + ":"
            + Self.reported(node == nil ? .null : frame).map { String($0) }.joined(separator: ",")
    }

    // The window beside the page and the keyboard. It may hold containers that say nothing, and the globe and dictation
    // buttons in their places. Each button has a whole pixel, as in `keyboardOnly`, because one that nobody can see is no dock.
    // Every node has to lie in its parent, and every container has to fill the app, lie under the keyboard, overhang it or
    // lie in one that does. One without any area draws nothing and takes no touch, so it may be anywhere if it holds nothing.
    // The window starts in the app's space. A node that has a place only in the panel's space begins that one, and all that
    // it holds stays there. The buttons share one space. A window that holds nothing at all gives no sign of what it is for.
    // None of this shows that it is transparent. A drag also needs a live hit through it, and a frame the target's hit and
    // the mark's pixels. What overhangs the keys is not asked to be transparent, because `covering` counts it with them.
    @MainActor private func layerOnly(_ window: XCUIElementSnapshot, in area: KeyboardArea, dock: inout Dock,
                                      refused: inout CGRect) -> Bool {
        var (tally, budget, fault) = (dock, 32, window.frame)
        var docks = (given: 0, turned: 0)
        walk = nil
        @MainActor func visit(_ node: XCUIElementSnapshot, within parent: CGRect, turned given: Bool, depth: Int) -> Bool {
            fault = node.frame
            budget -= 1
            let button = node.elementType == .button
            @MainActor func placed(_ bounds: CGRect) -> Bool {
                if button { return area.allowsDock(bounds) }
                let covered = area.band.encloses(bounds) || area.overhangs(bounds) || !parent.matches(area.app) && parent.encloses(bounds)
                return bounds.matches(area.app) || depth > 0 && covered
            }
            let (raw, moved) = (node.frame.aligned, node.frame.turnedLeft(in: area.app))
            let turned = given || area.left && !placed(raw) && placed(moved)
            let bounds = turned ? moved : raw
            @MainActor func refuse(_ reason: WalkFailure) -> Bool {
                walk = walkReport(reason, node, depth: depth, turned: turned, counts: [0, tally.count, tally.count])
                return false
            }
            guard budget >= 0, depth <= 8 else { return refuse(.limit) }
            guard node.frame.finiteBounds else { return refuse(.bounds) }
            if button {
                let docked = placed(bounds)
                guard keyboardNode(.button, label: node.label, title: node.title, placeholder: node.placeholderValue,
                                   identifier: node.identifier, value: node.value, leaf: node.children.isEmpty, docked: docked)
                else { return refuse(docked ? .attribute : .strip) }
                guard !node.frame.sliver else { return refuse(.size) }
                guard parent.encloses(bounds) else { return refuse(.outside) }
                docks = (docks.given + (turned ? 0 : 1), docks.turned + (turned ? 1 : 0))
                guard docks.given == 0 || docks.turned == 0 else { return refuse(.spaces) }
                return tally.add(node.label, at: bounds, beside: true) || refuse(.docks)
            }
            guard node.elementType == (depth == 0 ? .window : .other) else { return refuse(.type) }
            guard unnamed(node), node.label.isEmpty else { return refuse(.attribute) }
            if depth > 0 && node.children.isEmpty && !node.frame.usable { return true }
            guard placed(bounds), parent.encloses(bounds) else { return refuse(.outside) }
            guard depth > 0 || !node.children.isEmpty else { return refuse(.nowhere) }
            return node.children.allSatisfy { visit($0, within: bounds, turned: turned, depth: depth + 1) }
        }
        let clear = visit(window, within: area.app, turned: false, depth: 0)
        refused = clear ? .null : fault
        if clear { dock = tally }
        return clear
    }

    // The first node that spoke against the last lane, or nothing if no node did.
    private var blocker: (reason: LaneGuard, root: Int, walk: String?, frame: CGRect)?

    // Numbers only: the guard, the windows, the app's direct children and which of them it was, the node as in RWNODE with
    // rule 0 where no walk of a keyboard refused it, its bounds as read, and the lane.
    @MainActor private func laneReport(_ roots: [XCUIElementSnapshot], lane: DragTrack?) -> String {
        let (reason, root, walk, frame) = blocker ?? (.host, 0, nil, .null)
        let windows = roots.filter { $0.elementType == .window }.count
        let head = [reason.rawValue] + [windows, roots.count, root].map { min($0, 99) }
        let path = lane.map { [$0.x, $0.top, $0.bottom].map { Int($0.rounded()) } } ?? [-4097, -4097, -4097]
        let node = walk ?? walkReport(nil, nil, depth: 0, turned: false, counts: [0, 0, 0])
        let bounds = (Self.reported(frame) + path).map { String($0) }.joined(separator: ",")
        return (head.map { String($0) } + [node, bounds]).joined(separator: ":")
    }

    // No pixels leave the app on a drag, so few names matter here: that of a button beside the keys, and that a key without
    // any size has one. What matters is what could take the touch: the page's siblings, and any other window. One may hold
    // only the docked keyboard, and one more only blank layers. Send is accepted under the same windows, and then there is no
    // `lane` that a node could lie across.
    @MainActor private func sendOwnership(_ roots: [XCUIElementSnapshot], sample: Layout, lane: DragTrack?,
                                          left: Bool, pierced: Bool) -> Bool {
        let area = KeyboardArea(app: sample.app, keys: sample.keys, left: left)
        let windows = roots.filter { $0.elementType == .window }
        let roles = windows.map { Self.role(of: $0, page: Self.privatePage) }
        blocker = nil
        walk = nil
        tellWindows(roles)
        func refuse(_ reason: LaneGuard, root: Int = 0, frame: CGRect = .null) -> Bool {
            blocker = (reason, root, nil, frame)
            return false
        }
        let places = roots.indices.filter { roots[$0].elementType == .window }
        let extra = roles.firstIndex(of: .other)
        guard Self.isEditing(roots, roles) else {
            // The line describes the window that holds neither the page nor a keyboard, if there is one.
            let other = extra.map { windows[$0] }
            blocker = (.windows, extra.map { places[$0] + 1 } ?? 0,
                       walkReport(nil, other, depth: 0, turned: false, counts: [0, 0, 0]), other?.frame ?? .null)
            return false
        }
        guard lane?.clearsKeyboard(sample.keys, in: sample.app) != false else { return refuse(.keyboard, frame: sample.keys) }
        var dock = Dock()
        var refused = CGRect.null
        // The third window comes first, so that its dock buttons count when the keyboard asks for one.
        if let extra {
            guard layerOnly(windows[extra], in: area, dock: &dock, refused: &refused) else {
                blocker = (.layer, places[extra] + 1, walk, refused)
                tellWindows(roles, at: extra + 1, frame: refused)
                return false
            }
            guard pierced else { return refuse(.hit, root: places[extra] + 1, frame: windows[extra].frame) }
        }
        for (index, root) in roots.enumerated() where extra.map({ places[$0] }) != index {
            if root.elementType == .window && !holds(root, Self.privatePage) {
                guard keyboardOnly(root, in: area, named: false, dock: &dock, refused: &refused) else {
                    blocker = (.board, index + 1, walk, refused)
                    tellWindows(roles, at: (places.firstIndex(of: index) ?? 0) + 1, frame: refused)
                    return false
                }
                continue
            }
            guard !holds(root, Self.privatePage) || root.frame.aligned.matches(sample.app)
            else { return refuse(.page, root: index + 1, frame: root.frame) }
            guard laneClear(root, path: lane?.path ?? .null, in: area, dock: &dock) else {
                blocker?.root = index + 1
                return false
            }
        }
        return true
    }

    // `track` keeps the lane clear of the page's own controls. Around the page, only the containers that hold it,
    // the bars or the orientation mark may lie across the lane. J23 read the keyboard in the panel's space. Another node
    // could be as well, so in landscapeLeft the lane has to be clear of both readings of every node.
    @MainActor private func laneClear(_ node: XCUIElementSnapshot, path: CGRect, in area: KeyboardArea, dock: inout Dock,
                                      depth: Int = 0) -> Bool {
        @MainActor func refuse(_ reason: LaneGuard) -> Bool {
            let walk = walkReport(nil, node, depth: depth, turned: reason == .turned, counts: [0, 0, 0])
            blocker = (reason, 0, walk, node.frame)
            return false
        }
        if Self.privatePage(node) { return !holds(node) { $0.elementType == .keyboard } || refuse(.nested) }
        guard node.frame.finiteBounds else { return refuse(.bounds) }
        let container = [XCUIElement.ElementType.window, .other].contains(node.elementType) && holds(node) {
            Self.privatePage($0) || [.navigationBar, .tabBar].contains($0.elementType)
                || $0.identifier == "fixture-traits-dark-large-compact"
        }
        if node.elementType == .keyboard || (!container && holds(node) { $0.elementType == .keyboard }) {
            var refused = CGRect.null
            // A bare keyboard cannot show dock buttons that sit beside it. The path test covers those.
            let clear = keyboardOnly(node, in: area, named: false, whole: node.elementType != .keyboard, dock: &dock,
                                     refused: &refused)
            if !clear { blocker = (.beside, 0, walk, refused) }
            return clear
        }
        guard container || !node.frame.intersection(path).usable else { return refuse(.raw) }
        // A bar in its place is wider than the panel, so it was read in the app's space. If this screen explains all that
        // it holds, and inside it, then no part of it can be in the lane either. One stray part and every part is judged in
        // both spaces, because something else could be over the app there.
        if let host = TypedHost.screen("Test", marker: "fixture-traits-dark-large-compact"), let part = host.part(node),
           [TypedHost.Part.navigation, .tabs].contains(part), host.stray(part, node, app: area.app) == nil { return true }
        guard container || !area.left || !node.frame.turnedLeft(in: area.app).intersection(path).usable
        else { return refuse(.turned) }
        for child in node.children where !laneClear(child, path: path, in: area, dock: &dock, depth: depth + 1) { return false }
        return true
    }

    @MainActor private func track(in scroll: XCUIElement, frame: CGRect, visible: CGRect, window: CGRect,
                                  keys: CGRect?, editor: CGRect?, covered: RevealStep?, app: XCUIApplication,
                                  probe: SendProbe?, judged: PageSearch.Place?, named: Bool,
                                  target: (tree: XCUIElementSnapshot, others: [PageSearch.Namesake: Int])?,
                                  left: Bool, clock: ReadClock, trace: inout RevealTrace) -> Result<DragTrack, SendFailure> {
        // A read that was due too late has not begun, and says nothing about the page.
        func refusal(_ reason: SendFailure) -> Result<DragTrack, SendFailure> { .failure(clock.cut ? .readDeadline : reason) }
        guard clock.read({ app.state }) == .runningForeground else { return refusal(.unsafeState) }
        guard frame.encloses(visible), window.encloses(visible) else { return .failure(.staleGeometry) }
        var nodes = probe?.content ?? []
        var controls = [CGRect]()
        if probe == nil {
            // One tree answers for every kind of overlay at one moment. It also has to show the page that was judged, still
            // the only one and in the same place of the same window, and the row once in it, where it was. The page may have
            // scrolled by itself since the direction was chosen.
            @MainActor func shown() -> Result<PageSearch.Place, SendFailure> {
                guard let screen = clock.read({ try? app.snapshot() }), let now = descendants(screen), let judged
                else { return .failure(clock.cut ? .readDeadline : .noSnapshot) }
                let overlays: [XCUIElement.ElementType] = [.alert, .sheet, .popover, .menu, .webView]
                guard !now.contains(where: { overlays.contains($0.elementType) }) else { return .failure(.unsafeState) }
                // The last tree comes after the live reads of the keyboard. One that opened or rose since then may cover the lane.
                let boards = now.filter { $0.elementType == .keyboard }.map {
                    covering($0.frame.keyboard(in: window, left: left), in: screen.children, app: window, left: left)
                }
                guard boards.count <= (keys == nil ? 0 : 1),
                      boards.allSatisfy({ board in board.usable && keys.map { board.minY + 1e-8 >= $0.minY } == true })
                else { return .failure(.keyboard) }
                var search = PageSearch(screen, left: left)
                switch search.page(named ? judged.page.identifier : nil) {
                case .success(let place):
                    guard place.page.identifier == judged.page.identifier, place.page.frame.aligned.matches(frame),
                          place.window.frame.aligned.matches(window),
                          target.flatMap({ place.refusal(of: $0.tree, others: $0.others) }) == nil else { return .failure(.staleGeometry) }
                    return .success(place)
                case .failure(let end):
                    trace.page = "\(end.rawValue):" + search.report
                    return .failure(SendFailure(end) ?? .staleGeometry)
                }
            }
            if case .failure(let reason) = shown() { return .failure(reason) }
            guard clock.read({ app.frame.aligned })?.matches(window) == true else { return refusal(.staleGeometry) }
            // A page that has left is refused here with a reason. A property read would end the case without one. The
            // drag is anchored to the app's corner, so only the app's own frame has to be confirmed live.
            guard clock.read({ seen(scroll, as: .scrollView) })?.matches(frame) == true else { return refusal(.staleGeometry) }
            // A keyboard that has closed since the tree only leaves more room. One that opened or rose may cover the lane.
            // It can also leave between the count and the read, so both are made once more.
            for again in [true, false] {
                guard let boards = clock.read({ app.keyboards.count }), boards <= (keys == nil ? 0 : 1) else { return refusal(.keyboard) }
                guard boards == 1, let keys else { break }
                if let board = clock.read({ seen(app.keyboards.element, as: .keyboard) })?.keyboard(in: window, left: left) {
                    guard board.usable, board.minY + 1e-8 >= keys.minY else { return .failure(.keyboard) }
                    break
                }
                guard again else { return refusal(.keyboard) }
            }
            // The tree that shows what could take the touch is the last read before the press. It is the whole app's again,
            // because a tree of the page alone shows no window and no second row that came since.
            let place: PageSearch.Place
            switch shown() {
            case .success(let last): place = last
            case .failure(let reason): return .failure(reason)
            }
            guard place.page.isEnabled, let found = descendants(place.page) else { return .failure(.staleGeometry) }
            nodes = found
            controls = place.extras.flatMap { $0.places }
        }
        for node in nodes {
            switch node.elementType {
            case .textField, .textView, .secureTextField, .searchField:
                let bounds = node.frame
                guard bounds.finiteBounds else { return .failure(.invalidControl) }
                if bounds.usable { controls.append(DragTrack.padded(bounds)) }
            case .other, .staticText, .image, .activityIndicator, .progressIndicator: break
            // Any other type may act on a touch, whether or not this harness has seen it before.
            default:
                guard node.frame.finiteBounds else { return .failure(.invalidControl) }
                controls.append(node.frame)
            }
        }
        trace.crowd = controls.filter { $0.intersection(visible).usable }.count
        func path(avoiding failed: CGFloat?) -> DragTrack? {
            DragTrack.make(scroll: frame, viewport: visible, window: window, editor: editor, controls: controls,
                           covered: covered, interior: probe == nil, avoiding: failed)
        }
        // If only the lane that failed is free, the page does not move. If none is, that says nothing about the page.
        guard let lane = path(avoiding: trace.stuck)
        else { return .failure(trace.stuck != nil && path(avoiding: nil) != nil ? .stalled : .noTrack) }
        if let probe {
            @MainActor func refused() -> Result<DragTrack, SendFailure>? {
                if let sample = probe.last,
                   sendOwnership(probe.roots, sample: sample, lane: lane, left: probe.left, pierced: probe.pierced) { return nil }
                probe.fault = laneReport(probe.roots, lane: lane)
                return .failure(.windowIdentity)
            }
            if let failure = refused() { return failure }
            // The press follows this answer. A hit that is denied now is the same refusal as one that was denied before.
            if let reason = probe.again(app) { return .failure(reason) }
            if probe.asked != nil, !probe.pierced, let failure = refused() { return failure }
        }
        return .success(lane)
    }

    // What an ordinary reveal last knew. J23 left only the line of its caller. It travels as numbers in a fixed form.
    private struct RevealTrace {
        var swipes = 0, again = 0, looks = 0, crowd = 0
        var waited = Duration.zero
        var step = RevealStep.invalid
        var settled = false, hits = false, covered = false, reversed = false
        var viewport = CGRect.null, keys: CGRect?, target: CGRect?
        // Every look since the last drag, by how far it came, and the scrolls in the last look's tree.
        var ends = LookEnd.allCases.map { _ in 0 }, end = LookEnd.whole
        var opening: Duration?, first: Duration?, longest = Duration.zero
        var scrolls = [0, 0, 0, 0, 0]
        // What spoke against the page, if the last tree had none. And the last drag: its way, its lane, the controls that
        // the lane avoided, where the row was before it, and the failed lane that it kept away from, if it was made for that.
        var page: String?
        var lane: DragTrack?, down = false, crowded = 0, before: CGRect?, avoided: CGFloat?
        // The last drag's own lane, once a look has shown that the drag brought nothing closer. The next lane has to keep
        // away from it until a drag has been made, however many looks and tries that takes.
        var stuck: CGFloat?
        // The last look that saw everything: when it ended, its step, and the edges of the viewport and the row.
        var known = [0, 0, -4097, -4097, -4097, -4097]

        // What one look at the page decides. A look can end before it has seen all of it, and then the line has to say so
        // and not show an earlier look. The counts, the time and the turns go on.
        mutating func forget() {
            (step, crowd) = (.invalid, 0)
            (settled, hits, covered) = (false, false, false)
            (viewport, keys, target) = (.null, nil, nil)
            (page, scrolls) = (nil, [0, 0, 0, 0, 0])
        }

        // A drag begins a new decision with a time of its own.
        mutating func renew() {
            (looks, waited, end) = (0, .zero, .whole)
            ends = ends.map { _ in 0 }
            (opening, first, longest) = (nil, nil, .zero)
            known = [0, 0] + Self.edges(nil) + Self.edges(nil)
            forget()
        }

        mutating func open(_ time: Duration) {
            looks += 1
            waited = time
            opening = opening ?? time
            forget()
        }

        mutating func close(_ end: LookEnd, _ time: Duration) {
            let spent = time - waited
            self.end = end
            ends[end.rawValue] += 1
            waited = time
            first = first ?? spent
            longest = max(longest, spent)
            if end == .whole { known = [Self.number(time), step.rawValue] + Self.edges(viewport) + Self.edges(target) }
        }

        private static func edges(_ rect: CGRect?) -> [Int] {
            guard let rect, rect.finiteBounds, abs(rect.minY) <= 4096, abs(rect.maxY) <= 4096 else { return [-4097, -4097] }
            return [Int(rect.minY.rounded()), Int(rect.maxY.rounded())]
        }

        private static func number(_ time: Duration) -> Int {
            let parts = time.components
            return min(Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000), 99_999)
        }

        // The same event as `text` below: the last look's end, the time before the first look, what that one took and the
        // longest took, all looks by their ends, the scrolls, and the last look that saw everything. A look that the deadline
        // cut short has no end and is not counted. It still began when it began, and its time may be the longest.
        func history(_ index: Int, line: UInt) -> String {
            let times = [opening ?? waited, first ?? .zero, longest].map(Self.number)
            let parts: [[Int]] = [times, ends.map { min($0, 999) }, scrolls.map { min($0, 99) }, known]
            let numbers = parts.map { $0.map { String($0) }.joined(separator: ",") }.joined(separator: ":")
            return "RWLOOK:\(index):\(min(line, 9999)):\(swipes):\(again):\(end.rawValue):" + numbers
        }

        // The scroll that spoke against the page, with the look's end in front.
        func rival(_ index: Int, line: UInt) -> String? { page.map { "RWPAGE:\(index):\(min(line, 9999)):" + $0 } }

        // The last drag. J25 told of one that moved nothing, and not where it was. A drag that kept away from a failed lane
        // names that one, and any other names its own if it failed.
        func movement(_ index: Int, line: UInt) -> String? {
            guard let lane, swipes > 0 else { return nil }
            let path = [lane.x, lane.top, lane.bottom].map { Int($0.rounded()) }
            let old = (avoided ?? stuck).map { Int($0.rounded()) } ?? -4097
            let numbers: [Int] = path + [min(crowded, 999)] + Self.edges(before) + [old]
            return "RWDRAG:\(index):\(min(line, 9999)):\(swipes):\(down ? 2 : 1):" + numbers.map { String($0) }.joined(separator: ",")
        }

        func text(_ index: Int, line: UInt, reason: SendFailure) -> String {
            let time = Self.number(waited)
            let flags = [target != nil, hits, settled, covered, reversed].map { $0 ? "1" : "0" }.joined()
            let numbers = [viewport, target, keys].flatMap(Self.edges) + [min(crowd, 999), min(looks, 999), time]
            return "RWROW:\(index):\(min(line, 9999)):\(reason.rawValue):\(swipes):\(again):\(step.rawValue):\(flags):"
                + numbers.map { String($0) }.joined(separator: ",")
        }
    }

    @discardableResult
    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication, scoped: XCUIElement? = nil,
                                   probe: SendProbe? = nil, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let begin = ProcessInfo.processInfo.systemUptime
        var finished = false
        @MainActor func finish() {
            guard !finished else { return }
            finished = true
            revealTime += ProcessInfo.processInfo.systemUptime - begin
        }
        defer { finish() }
        var trace = RevealTrace()
        // Where Send was when a live hit of this decision did not reach it. Another place, a later hit that does reach it and a
        // drag each make that old.
        var denied: Layout?
        @MainActor func fail(_ given: SendFailure) -> Bool {
            var reason = given
            // If only the time has ended the decision since then, Send was still covered. Whichever check met the end says so.
            // The last look may have been cut short after its tree, and that tree can already show Send in another place.
            if let probe, let denied, [.readDeadline, .unsettled].contains(given), probe.end.map(denied.field.matches) != false {
                reason = .notHittable
                probe.recall(denied)
            }
            if let probe { probe.report(reason) } else if let caseNumber {
                NSLog("%@", trace.text(caseNumber, line: line, reason: reason))
                if reason != .container { NSLog("%@", trace.history(caseNumber, line: line)) }
                if [.noPage, .manyPages, .pageHost].contains(reason), let page = trace.rival(caseNumber, line: line) { NSLog("%@", page) }
                if let drag = trace.movement(caseNumber, line: line) { NSLog("%@", drag) }
            }
            finish()
            failOnce("Unable to reveal the requested control", file: file, line: line)
            return false
        }

        var scroll = scoped ?? app.scrollViews.firstMatch
        probe?.test = self
        if probe == nil && !scroll.waitForExistence(timeout: 5) { return fail(.container) }
        // The name of the page that the caller meant. Without one, the page is the only scroll of each tree.
        var name: String?
        var previous: (CGRect, CGRect)?
        var lastDown: Bool?
        var reversed = false
        var swipes = 0
        var again = 0
        // Whether the one drag on another lane has been made.
        var recovered = false
        let left = XCUIDevice.shared.orientation == .landscapeLeft
        // Send keeps its four drags and its two seconds. An ordinary row can be further away on a page at the largest
        // type, and it makes more reads for each look.
        let limit = probe == nil ? 6 : 4
        let patience: TimeInterval = probe == nil ? 10 : 2
        // Each decision has one deadline, from the last drag to the next. The first look counts, and so do a second and a
        // third try. After it no read begins, and nothing is accepted or dragged. J24 waited 20 s here, because the time
        // began anew after the first look. Only the one read that has already started can still end later. What comes before
        // the first decision is in none of them: the wait of up to five seconds for a scroll, and the orientation above.
        var began = ContinuousClock.now
        while true {
            let deadline = began.advanced(by: .seconds(patience))
            let clock = ReadClock(deadline)
            var looked = probe != nil
            var frame = CGRect.zero
            var window = CGRect.zero
            var visible = CGRect.zero
            var cover: CGRect?
            var target: CGRect?
            var row: (tree: XCUIElementSnapshot, others: [PageSearch.Namesake: Int])?
            var place: PageSearch.Place?
            var hits = false
            var step = RevealStep.invalid
            var refusal: SendFailure?
            var sendPoll = SendPoll()
            if let probe {
                probe.swipes = swipes
                probe.accepted = nil
                probe.clock = clock
            } else {
                // A second try may find no time left. What the first one saw is then no longer what the line is about.
                trace.forget()
                (trace.swipes, trace.again, trace.reversed) = (swipes, again, reversed)
                let rest = ContinuousClock.now.duration(to: deadline).components
                let time = Double(rest.seconds) + Double(rest.attoseconds) / 1e18
                guard time > 0 else {
                    trace.waited = began.duration(to: ContinuousClock.now)
                    return fail(.readDeadline)
                }
                // XCTest's own wait first looks after about a second, also for a row that is there. J26 began both of its
                // failed looks that late.
                _ = until(timeout: min(1, time), deadline: deadline) { clock.read({ element.exists }) == true }
            }
            var poll = RevealPoll(limit: .seconds(patience))
            let started = ContinuousClock.now
            trace.waited = began.duration(to: started)
            let settled = until(timeout: patience, deadline: deadline) {
                if let probe {
                    if let reason = probe.scan(app) {
                        refusal = reason
                        return true
                    }
                    guard let sample = probe.last else { refusal = .invalid; return true }
                    frame = sample.page
                    window = sample.app
                    visible = sample.viewport
                    target = sample.field
                    if denied?.matches(sample) == false { denied = nil }
                    // Only its place counts here. What is over Send is asked live, when this place has settled.
                    hits = true
                } else {
                    let (earlier, known) = (trace, looked)
                    looked = true
                    trace.open(began.duration(to: ContinuousClock.now))
                    @MainActor func restart(_ end: LookEnd) -> Bool {
                        // A look that the deadline cut short is none. The line then tells of the one before. The longest time
                        // still says how long this one took, and if it was the first, the opening says when it began.
                        if clock.cut {
                            let (time, start) = (began.duration(to: ContinuousClock.now), trace.waited)
                            (trace, looked) = (earlier, known)
                            (trace.opening, trace.waited) = (trace.opening ?? start, time)
                            trace.longest = max(trace.longest, time - start)
                            return false
                        }
                        poll = RevealPoll(limit: .seconds(patience))
                        step = .invalid
                        trace.close(end, began.duration(to: ContinuousClock.now))
                        return false
                    }
                    // Two samples have to fit in the wait after a drag, so one tree supplies every count and bar.
                    guard let tree = clock.read({ try? app.snapshot() }) else { return restart(.noTree) }
                    guard let nodes = descendants(tree) else { return restart(.largeTree) }
                    var search = PageSearch(tree, left: left)
                    trace.scrolls = search.counts
                    var answer = search.page(name)
                    // The caller's page is asked for its name once, and only when the tree shows one page. With two, the
                    // query has no answer, and the look would not say why.
                    if scoped != nil, name == nil, case .success = answer {
                        name = clock.read { try? scroll.snapshot() }?.identifier
                        guard name != nil else { return restart(.pageUnread) }
                        answer = search.page(name)
                    }
                    // A page can leave and come back while the screen changes, or there can be two for a moment. That is
                    // no sample, and the next look asks again.
                    let found: PageSearch.Place
                    switch answer {
                    case .success(let only): found = only
                    case .failure(let end):
                        trace.page = "\(end.rawValue):" + search.report
                        return restart(end)
                    }
                    if scoped == nil { scroll = PageSearch.element(found.page, in: app) }
                    guard let page = clock.read({ self.seen(scroll, as: .scrollView) }) else { return restart(.pageUnread) }
                    guard page.matches(found.page.frame.aligned) else { return restart(.pageMoved) }
                    place = found
                    frame = page
                    window = found.window.frame.aligned
                    let boards = nodes.filter { $0.elementType == .keyboard }
                    let tabs = nodes.filter { $0.elementType == .tabBar }
                    let headers = nodes.filter { $0.elementType == .navigationBar }
                    guard boards.count <= 1, tabs.count <= 1, headers.count <= 1 else {
                        trace.close(.barsTwice, began.duration(to: ContinuousClock.now))
                        refusal = .ambiguous
                        return true
                    }
                    // An opening or closing keyboard shows up as a different count. Sample again until both agree.
                    guard clock.read({ app.keyboards.count }) == boards.count else { return restart(.boardCount) }
                    cover = nil
                    if let board = boards.first?.frame.keyboard(in: window, left: left) {
                        // It may have closed since the count. The two frames may also differ, and an ordinary row
                        // only has to clear the higher edge, and what the tree shows over that.
                        guard let later = clock.read({ self.seen(app.keyboards.element, as: .keyboard) })?.keyboard(in: window, left: left)
                        else { return restart(.boardUnread) }
                        guard later.usable, board.usable else { return restart(.boardShape) }
                        let top = min(later.minY, covering(board, in: tree.children, app: window, left: left).minY)
                        cover = CGRect(x: later.minX, y: top, width: later.width, height: later.maxY - top)
                    }
                    visible = frame.visible(in: window, nav: headers.first?.frame.aligned,
                                            tab: tabs.first?.frame.aligned, keys: cover)
                    row = nil
                    if visible.usable {
                        // The query found one match. What else has its name, such as a text, is no second one, and the last
                        // trees may show nothing more that has it.
                        row = clock.read { try? element.snapshot() }.map { ($0, found.namesakes(of: $0)) }
                        // Several matches throw as well as one that cannot be read, and neither is a row that still has to
                        // appear. The first match only says which of the two it was. It cannot stand for the row.
                        if row == nil, clock.read({ element.exists }) != false {
                            let first = clock.read { try? element.firstMatch.snapshot() }
                            return restart(first.flatMap { found.refusal(of: $0, others: [:]) } ?? .rowUnread)
                        }
                        // A row that the query finds is in this tree too, once, in this page and in the same place. A
                        // control beside the page, or in another window, is not the row of this page.
                        if let row, let end = found.refusal(of: row.tree, others: row.others) { return restart(end) }
                    }
                    target = row?.tree.frame.aligned
                    // With a second match this read would end the case without a code. The next tree shows both. Only a row
                    // that is all in view is asked, because `RevealStep.next` uses no other answer. In case 1 of J26 this
                    // question took more than 0.9 s for a row under the tab bar, and the time was over.
                    if let target, visible.encloses(target) {
                        guard let answer = clock.read({ element.firstMatch.isHittable }) else { return restart(.rowUnread) }
                        hits = answer
                    } else { hits = false }
                }
                step = RevealStep.next(frame: target, viewport: visible, hittable: hits, swipes: swipes, limit: limit,
                                       previous: previous, sending: probe != nil)
                guard let probe, let sample = probe.last else {
                    let current = RevealPoll.Sample(scroll: frame, window: window, viewport: visible,
                                                    target: target, hittable: hits, step: step)
                    let elapsed = began.duration(to: ContinuousClock.now)
                    let done = poll.observe(current, afterDrag: swipes > 0, elapsed: elapsed)
                    // A keyboard on its way reaches below the screen, and then no part of the page is known to be free.
                    let shape: LookEnd = cover.map { window.encloses($0) } == false ? .boardShape : .noViewport
                    (trace.step, trace.hits) = (step, hits)
                    (trace.viewport, trace.keys, trace.target) = (visible, cover, target)
                    trace.close(visible.usable ? .whole : shape, elapsed)
                    // A row that rests and still cannot be hit after two seconds has something over it.
                    let rested = started.duration(to: ContinuousClock.now) >= .seconds(2)
                    return done || (poll.covered && rested && elapsed <= .seconds(patience))
                }
                switch sendPoll.observe(sample, step: step, swipes: swipes, now: ContinuousClock.now, deadline: deadline) {
                case .waiting: return false
                case .decide: return true
                case .refuse(let reason):
                    refusal = reason
                    return true
                }
            }
            if let refusal { return fail(refusal) }
            if !settled, probe != nil { return fail(.unsettled) }
            guard looked else { return fail(.readDeadline) }
            (trace.settled, trace.covered) = (settled, poll.covered)
            let blocked = !settled || (probe == nil && step == .waitForHit)
            if blocked && (step != .waitForHit || !poll.covered) { return fail(SendFailure(trace.end) ?? .unsettled) }
            // What settled in time may still have been read too late to be accepted or dragged.
            if ContinuousClock.now >= deadline { return fail(.readDeadline) }
            var covered: RevealStep?
            if blocked {
                // A fixed footer can cover an ordinary row within the scroll's
                // nominal bounds. Move it inward only after the hit wait expires.
                step = RevealStep.next(frame: target, viewport: visible, hittable: hits, swipes: swipes, limit: limit,
                                       previous: previous, sending: probe != nil, fallback: scoped == nil)
            }
            // Case 1 of J25 dragged once and gave up, because its row was where it had been. An ordinary row gets one more
            // drag, the same way and on another lane. If that brings it no closer either, the page does not move. The two
            // places can be compared only in one viewport. In another one, what an earlier look said still holds.
            if probe == nil, [.up, .down, .stalled].contains(step), let previous, let target, let lastDown,
               previous.1.matches(visible) {
                trace.stuck = nil
                if !RevealStep.progressed(from: previous, to: target, in: visible, down: lastDown) {
                    trace.stuck = trace.lane?.x
                    let way = RevealStep.next(frame: target, viewport: visible, hittable: hits, swipes: swipes, limit: limit,
                                              fallback: blocked && scoped == nil)
                    step = !recovered && way == (lastDown ? .down : .up) ? way : .stalled
                }
            }
            if blocked && scoped == nil { covered = step }
            if let probe {
                guard let first = probe.first, let sample = probe.last else { return fail(.invalid) }
                if let reason = SendFailure.motion(first: first, current: sample.field,
                                                   expected: probe.initial.keys, keyboard: sample.keys) {
                    return fail(reason)
                }
                if step == .ready {
                    if let reason = probe.confirm(app, scroll, pressing: false) {
                        // What is over Send may still leave. The same two seconds go on.
                        denied = reason == .notHittable ? sample : probe.hittable ? nil : denied
                        guard reason == .notHittable, sendPoll.observe(sample, step: .waitForHit, swipes: swipes, now: ContinuousClock.now,
                                                                       deadline: deadline) == .waiting
                        else { return fail(reason) }
                        continue
                    }
                    if ContinuousClock.now >= deadline { return fail(.readDeadline) }
                    probe.accepted = sample
                }
            }
            // For a covered row this is the way to drag it, or why it cannot be dragged, and no longer the wait for a hit.
            trace.step = step
            switch step {
            case .ready: return true
            case .invalid: return fail(.invalid)
            case .oversized: return fail(.oversized)
            case .horizontal: return fail(.horizontal)
            case .tooSmall: return fail(.tooSmall)
            case .waitForHit: return fail(.notHittable)
            case .exhausted: return fail(.exhausted)
            case .missing:
                // Lazy rows may not exist in the accessibility tree until scrolled into view.
                guard probe == nil && swipes < limit else { return fail(.missing) }
            case .stalled: return fail(.stalled)
            case .up, .down: break
            }
            let down = step == .down
            let turns = lastDown.map { $0 != down } ?? false
            if turns && reversed { return fail(.stalled) }
            // The lane comes from a tree taken after the live reads, so a change since the decision refuses the drag. Between
            // that tree and the press only the app's state is read and, with a third window, the hit through it once more.
            if let reason = probe?.confirm(app, scroll, pressing: true) { return fail(reason) }
            let lane: DragTrack
            switch track(in: scroll, frame: frame, visible: visible, window: window, keys: cover,
                         editor: probe?.initial.field, covered: covered, app: app, probe: probe, judged: place,
                         named: scoped != nil, target: row, left: left, clock: clock, trace: &trace) {
            case .success(let path): lane = path
            case .failure(let reason):
                // Nothing has been touched yet. A page that changed under the decision is judged afresh, twice at most and
                // in the time that is left.
                let passing: [SendFailure] = [.staleGeometry, .keyboard, .noSnapshot, .noPage, .manyPages, .pageHost]
                guard probe == nil, again < 2, passing.contains(reason), ContinuousClock.now < deadline
                else { return fail(reason) }
                again += 1
                continue
            }
            lastDown = down
            reversed = reversed || turns
            // The lane was judged in screen points, so it is pressed in screen points. A fraction of the page would
            // move with a page that changed after its last read. The app's corner does not, and its frame has just
            // been confirmed by a live read.
            let corner = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            @MainActor func point(_ y: CGFloat) -> XCUICoordinate {
                corner.withOffset(CGVector(dx: lane.x - window.minX, dy: y - window.minY))
            }
            let startPoint = point(down ? lane.top : lane.bottom)
            let endPoint = point(down ? lane.bottom : lane.top)
            if ContinuousClock.now >= deadline { return fail(.readDeadline) }
            previous = target.map { ($0, visible) }
            (trace.lane, trace.down, trace.crowded, trace.before) = (lane, down, trace.crowd, target)
            // Only a drag that is made uses up the other lane, and no later one has to keep away from it.
            (trace.avoided, recovered, trace.stuck) = (trace.stuck, recovered || trace.stuck != nil, nil)
            startPoint.press(forDuration: 0.05, thenDragTo: endPoint)
            swipes += 1
            denied = nil
            began = ContinuousClock.now
            trace.renew()
        }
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

    // The types and names a keyboard subtree may contain. `docked` says a control outside the keyboard lies in its
    // strip at a plausible size. A drag publishes nothing, so it leaves `named` off and this function skips the names. Two
    // other rules still read a label then: `isPoint`, and the roles in `Dock`.
    private func keyboardNode(_ type: XCUIElement.ElementType, label: String = "", title: String = "",
                              placeholder: String? = nil, identifier: String = "", value: Any? = nil,
                              leaf: Bool = false, inside: Bool = false, root: Bool = false,
                              zeroFrame: Bool = false, docked: Bool = false, named: Bool = true) -> Bool {
        guard !named || placeholder == nil || placeholder == "" else { return false }
        switch type {
        case .keyboard:
            guard !inside && !leaf else { return false }
            return !named || (unvalued(value) && (label.isEmpty || label == "Keyboard")
                && (title.isEmpty || title == "Keyboard") && (identifier.isEmpty || identifier == "Keyboard"))
        case .key, .button:
            guard leaf, inside || (type == .button && docked) else { return false }
            guard named else { return true }
            guard label.utf8.count <= 32, label.utf8.allSatisfy({ $0 < 128 }) else { return false }
            // One control can answer to several system names: "return" is identified as "Return", "numbers" as "more".
            let (globe, dictation) = (Dock.globe, Dock.dictation)
            let names: [Set<String>] = [["shift"], ["delete"], ["space"], ["return"], ["go"], globe, dictation,
                                        ["more", "numbers", "123", "more, numbers"], ["dock keyboard", "dock"],
                                        ["."], ["/"], [":"], [".com"], ["-"], ["@"]]
            let key = label.lowercased()
            let letter = key.utf8.count == 1 && key.utf8.allSatisfy { (97...122).contains($0) }
            let punctuation = [",", "?", "!", "'", ";", "_", "#", "&", "(", ")", "\""]
            // J25 had no "space" in landscape, and in its place in the row one key whose label is a blank or nothing. A walk
            // admits one of those where a space bar can be.
            let space: Set = ["space", " "]
            guard let group = names.first(where: { $0.contains(key) }) ?? (type == .key && inside && (key.isEmpty || key == " ") ? space : nil)
                    ?? (letter || (type == .key && punctuation.contains(key)) ? [key] : nil) else { return false }
            guard inside || group == globe || group == dictation else { return false }
            guard [title, identifier].allSatisfy({ $0.isEmpty || group.contains($0.lowercased()) }) else { return false }
            guard let value else { return true }
            guard let text = (value as? String)?.lowercased() else { return false }
            // The globe reports the keyboard it switches to.
            return ["", "0", "1", key].contains(text) || (group == globe && ["emoji", "english (us)"].contains(text))
        case .window, .other:
            let spacer = type == .other && inside && zeroFrame
            guard type == .other || (root && !inside), !leaf || spacer else { return false }
            return !named || (unvalued(value) && label.isEmpty && title.isEmpty && identifier.isEmpty)
        default: return false
        }
    }

    // Which rule ended a walk. J23 named a node by its bounds alone, and those fitted several rules and several nodes.
    private enum WalkFailure: Int {
        case limit = 1, bounds = 2, part = 3, content = 4, attribute = 5, type = 6, leaf = 7, outside = 8, size = 9
        case docks = 10, keyboard = 11, nowhere = 12, strip = 13, spaces = 14, keys = 15, noDock = 16, parts = 17
        case plane = 18, point = 19, space = 20
    }

    private static let kinds: [XCUIElement.ElementType] = [.window, .other, .keyboard, .key, .button, .staticText, .image,
                                                          .scrollView]

    @MainActor private static func kind(_ node: XCUIElementSnapshot) -> Int {
        (kinds.firstIndex(of: node.elementType) ?? kinds.count) + 1
    }

    // Numbers only: the rule, the kind of node, its depth and children, what the walk had counted, and which attributes
    // hold anything at all. The last bit says that the node was read in the panel's space.
    @MainActor private func walkReport(_ reason: WalkFailure?, _ node: XCUIElementSnapshot?, depth: Int, turned: Bool,
                                       counts: [Int]) -> String {
        let kind = node.map { Self.kind($0) } ?? 0
        let filled = node.map { node in
            [node.label, node.title, node.identifier, node.placeholderValue ?? ""].map { !$0.isEmpty }
                + [node.value != nil, node.value is String, !unvalued(node.value), turned]
        } ?? Array(repeating: false, count: 8)
        let numbers = [reason?.rawValue ?? 0, kind] + ([depth, node?.children.count ?? 0] + counts).map { min($0, 999) }
        return numbers.map { String($0) }.joined(separator: ":") + ":" + filled.map { $0 ? "1" : "0" }.joined()
    }

    // A walk ends at the first node it refuses, and J24's ended before the first key. This gives all of a refused
    // keyboard at once: how many nodes it holds, then four digits for each of the first 64 in the tree's order. They are
    // its kind, the attribute that speaks against it, what its bounds are, and its depth below the keyboard. The
    // attribute is the answer of `keyboardNode`, asked again without one of them. J25 had one digit for both answers, and
    // so its unlisted names hid every size.
    @MainActor private func census(_ board: XCUIElementSnapshot, in area: KeyboardArea) -> String? {
        let turned = turnsKeys(board, in: area)
        var nodes = [(node: XCUIElementSnapshot, depth: Int, plane: Bool)]()
        var level = board.children.map { (node: $0, depth: 1, plane: false) }
        while !level.isEmpty {
            nodes += level
            guard nodes.count <= 2048 else { return nil }
            level = level.flatMap { item in
                let plane = isPlane(item.node, depth: item.depth, in: area, turned: turned)
                return item.node.children.map { (node: $0, depth: item.depth + 1, plane: plane) }
            }
        }
        guard !nodes.isEmpty else { return nil }
        @MainActor func verdict(_ node: XCUIElementSnapshot, plane: Bool) -> Int {
            if plane && isPoint(node, in: area, turned: turned) { return 0 }
            @MainActor func fits(names: Bool = true, value: Bool = true, placeholder: Bool = true, named: Bool = true) -> Bool {
                keyboardNode(node.elementType, label: node.label, title: names ? node.title : "",
                             placeholder: placeholder ? node.placeholderValue : nil, identifier: names ? node.identifier : "",
                             value: value ? node.value : nil, leaf: node.children.isEmpty, inside: true,
                             zeroFrame: node.frame == .zero, named: named)
            }
            if fits() { return 0 }
            if !fits(named: false) { return 2 }
            if fits(names: false) { return 3 }
            if fits(value: false) { return 4 }
            if fits(names: false, value: false, placeholder: false) { return 5 }
            guard [XCUIElement.ElementType.key, .button].contains(node.elementType) else { return 6 }
            guard node.label.utf8.count <= 32, node.label.utf8.allSatisfy({ $0 < 128 }) else { return 7 }
            return node.label.utf8.count > 1 ? 9 : 8
        }
        // 0 is a place and a size that the kind may have, 1 a point on the keyboard and 2 one that is not, 3 a line, 4 less
        // than a pixel on one side wherever it is, 5 not inside the keyboard, 6 larger than a key, 7 no rectangle.
        @MainActor func shape(_ node: XCUIElementSnapshot) -> Int {
            guard node.frame.finiteBounds else { return 7 }
            if node.frame.width == 0 && node.frame.height == 0 { return area.holdsPoint(node.frame, turned: turned) ? 1 : 2 }
            guard node.frame.usable else { return 3 }
            guard !node.frame.sliver else { return 4 }
            let bounds = turned ? node.frame.turnedLeft(in: area.app) : node.frame.aligned
            guard area.keys.encloses(bounds) else { return 5 }
            return [XCUIElement.ElementType.key, .button].contains(node.elementType) && !area.allowsKey(bounds) ? 6 : 0
        }
        return "\(min(nodes.count, 999)):" + nodes.prefix(64).map {
            "\(Self.kind($0.node))\(verdict($0.node, plane: $0.plane))\(shape($0.node))\(min($0.depth, 9))"
        }.joined()
    }

    // The container of every key, two levels below the keyboard and at its bounds. J24 and J25 read one in both typed
    // frames.
    @MainActor private func isPlane(_ node: XCUIElementSnapshot, depth: Int, in area: KeyboardArea, turned: Bool) -> Bool {
        depth == 2 && node.elementType == .other && !node.children.isEmpty
            && (turned ? node.frame.turnedLeft(in: area.app) : node.frame.aligned).matches(area.keys)
    }

    // A key without any size, at a place on the keyboard. It cannot be seen, so its name need not be a known one. J25 gave
    // digit 9 to all six unlisted keys of both frames, which is a label of 2 to 32 ASCII characters. A letter has its size.
    @MainActor private func isPoint(_ node: XCUIElementSnapshot, in area: KeyboardArea, turned: Bool) -> Bool {
        node.elementType == .key && node.children.isEmpty && unnamed(node) && (2...32).contains(node.label.utf8.count)
            && node.label.utf8.allSatisfy { (32...126).contains($0) } && area.holdsPoint(node.frame, turned: turned)
    }

    // AX emptiness cannot prove transparency. Apart from the empty spacer inside the keyboard, every node must lie
    // in its parent and be a known control in a known place, or a container that leads to one. `refused` receives
    // the bounds of the first node that fails, or null when no single node is at fault. `whole` is false when the
    // tree starts at the keyboard and so cannot show its dock.
    // `host` is given for the page's window in a typed frame. The keyboard and its dock buttons may sit there beside
    // the page, wrapped or not, so one walk counts them over the whole window before it asks for the dock.
    // J23 gave the keyboard in the panel's space and the page in the app's. When the live keyboard proves that for this
    // tree, a node beside the keys may start the panel's space if it has a place only there, and what it holds stays in
    // it. The page, the bars and the mark never may. The keys share one space, which is the app's if they fit as given.
    // J24 refused one container in both typed frames for its identifier alone: two levels below the keyboard, at the
    // keyboard's own bounds, with 37 and 39 children and before any key. One such keyplane may have an identifier. What
    // it is called is not known and not asked. It then holds every key, and only the globe and dictation may be beside it.
    // J25 read that keyplane and stopped at a key in it without any size, in both frames and under both turns. A phone's
    // four rows have eight ends, and as many such points may be in the keyplane, for a drag as well as for a frame. They
    // count as keys, because the live query counts them too, and never among the 26 keys that have to be seen. Those are at
    // least 10 pt wide and high, which a key of a phone is several times over. A key or a button that has an area but not a
    // whole pixel is refused for its size, as it was read.
    // `dock` counts the globe and dictation over every window that is walked with it.
    // Case 4 of J26 had one blank bar that rested on the keys. Its window was the third of three, as the keyboard's was in the
    // typed frames. So the keyboard's own window may have one, beside the keyboard or what holds it. No typed frame has come
    // that far yet.
    @MainActor private func keyboardOnly(_ tree: XCUIElementSnapshot, in area: KeyboardArea, expectedKeys: Int? = nil,
                                         host: TypedHost? = nil, named: Bool = true, whole: Bool = true,
                                         dock: inout Dock, refused: inout CGRect) -> Bool {
        var observedKeys = 0
        var points = 0
        var seenKeys = 0
        var spaces = (all: 0, blank: 0)
        var tally = dock
        var controls = 0
        var docks = 0
        var turnedDocks = 0
        var base = 0
        var plane = (used: false, closed: false)
        var barred = false
        var parts = Set<TypedHost.Part>()
        var budget = host == nil ? 256 : 2048
        let deepest = host == nil ? 24 : 64
        var found = false
        var fault = tree.frame
        walk = nil
        let boards = ([tree] + (descendants(tree) ?? [])).filter { $0.elementType == .keyboard }
        let raw = area.left && boards.count == 1 && !boards[0].frame.aligned.matches(area.keys)
            && boards[0].frame.turnedLeft(in: area.app).matches(area.keys)
        @MainActor func refuse(_ reason: WalkFailure, _ node: XCUIElementSnapshot? = nil, depth: Int = 0,
                               turned: Bool = false) -> Bool {
            walk = walkReport(reason, node, depth: depth, turned: turned, counts: [observedKeys, controls, docks])
            return false
        }
        @MainActor func visit(_ node: XCUIElementSnapshot, within parent: CGRect, inside: Bool, turned given: Bool,
                              depth: Int, onPlane: Bool = false, leads: Bool = false) -> Bool {
            fault = node.frame
            var turned = given
            @MainActor func refused(_ reason: WalkFailure) -> Bool { refuse(reason, node, depth: depth, turned: turned) }
            guard depth <= deepest, budget > 0 else { return refused(.limit) }
            guard node.frame.finiteBounds else { return refused(.bounds) }
            budget -= 1
            let children = node.children
            if !inside, let host, let part = host.part(node) {
                guard !turned, parent.encloses(node.frame.aligned), parts.insert(part).inserted else { return refused(.part) }
                guard let stray = host.stray(part, node, app: area.app) else { return true }
                fault = stray
                return refused(.content)
            }
            if leads && !barred && isBar(node, in: area) && area.readings(node.frame).allSatisfy(parent.encloses) {
                barred = true
                return true
            }
            if raw && !turned && !inside && !area.explains(node.frame.aligned) {
                turned = area.explains(node.frame.turnedLeft(in: area.app))
                    && !holds(node) { host?.part($0) != nil }
            }
            let bounds = turned ? node.frame.turnedLeft(in: area.app) : node.frame.aligned
            let opens = inside && !plane.used && observedKeys == 0 && controls == docks
                && isPlane(node, depth: depth - base, in: area, turned: turned)
            if inside && node.elementType == .key && node.frame.width == 0 && node.frame.height == 0 {
                guard onPlane, points < 8, isPoint(node, in: area, turned: turned) else { return refused(.point) }
                (points, observedKeys, controls) = (points + 1, observedKeys + 1, controls + 1)
                return true
            }
            @MainActor func allowed(named: Bool) -> Bool {
                keyboardNode(node.elementType, label: node.label, title: node.title, placeholder: node.placeholderValue,
                             identifier: opens ? "" : node.identifier, value: node.value, leaf: children.isEmpty,
                             inside: inside, root: depth == 0, zeroFrame: node.frame == .zero,
                             docked: area.allowsDock(bounds), named: named)
            }
            guard allowed(named: named) else {
                let known: [XCUIElement.ElementType] = [.window, .other, .keyboard, .key, .button]
                return refused(allowed(named: false) ? .attribute : known.contains(node.elementType) ? .leaf : .type)
            }
            if node.elementType == .other && children.isEmpty { return true }
            if [XCUIElement.ElementType.key, .button].contains(node.elementType) && node.frame.sliver { return refused(.size) }
            guard parent.encloses(bounds) else { return refused(.outside) }
            if node.elementType == .key {
                observedKeys += 1
                seenKeys += min(bounds.width, bounds.height) >= 10 ? 1 : 0
            }
            if opens { plane.used = true }
            defer { if opens { plane.closed = true } }
            switch node.elementType {
            case .key, .button:
                controls += 1
                if !inside { docks += 1 }
                if !inside && turned { turnedDocks += 1 }
                if !inside || Dock.role(node.label) != nil {
                    guard tally.add(node.label, at: bounds, beside: !inside) else { return refused(.docks) }
                }
                guard inside else { return true }
                if named && node.elementType == .key && ["space", " ", ""].contains(node.label.lowercased()) {
                    spaces.all += 1
                    if node.label.lowercased() != "space" { spaces.blank += 1 }
                    guard spaces.blank == 0 || (spaces.all == 1 && onPlane && area.allowsSpace(bounds)) else { return refused(.space) }
                }
                guard !named || !plane.closed || Dock.role(node.label) != nil && node.elementType == .button
                else { return refused(.plane) }
                return area.allowsKey(bounds) || refused(.size)
            case .keyboard:
                guard !found, bounds.matches(area.keys) else { return refused(.keyboard) }
                found = true
                base = depth
                let turns = turned && turnsKeys(node, in: area)
                return children.allSatisfy { visit($0, within: bounds, inside: true, turned: turns, depth: depth + 1) }
            default:
                let before = (found, controls, parts.count)
                let leads = host == nil && tree.elementType == .window && !inside && holds(node) { $0.elementType == .keyboard }
                guard children.allSatisfy({
                    visit($0, within: bounds, inside: inside, turned: turned, depth: depth + 1, onPlane: opens, leads: leads)
                }) else { return false }
                fault = node.frame
                if parts.count > before.2 { return true }
                guard controls > before.1 else { return refused(.nowhere) }
                return inside || found != before.0 || area.inStrip(bounds) || area.joinsStrips(bounds) || refused(.strip)
            }
        }
        guard visit(tree, within: area.app, inside: false, turned: false, depth: 0) else {
            refused = fault
            return false
        }
        refused = .null
        if let host {
            guard parts == host.parts, isShallow(tree, limit: deepest) else { return refuse(.parts) }
            // With the keyboard in a window of its own, its dock buttons belong there too.
            if !found { return controls == 0 || refuse(.docks) }
        }
        // Two dock buttons in two spaces would let one of them stand for a button somewhere else.
        guard turnedDocks == 0 || turnedDocks == docks else { return refuse(.spaces) }
        guard found && seenKeys >= 26 && (expectedKeys == nil || observedKeys == expectedKeys)
        else { return refuse(.keys) }
        dock = tally
        return !whole || !area.needsDock || tally.beside > 0 || refuse(.noDock)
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
        XCTAssertTrue(keyboardNode(.key, label: "?", leaf: true, inside: true))
        XCTAssertTrue(keyboardNode(.key, label: "more, numbers", identifier: "123", leaf: true, inside: true))
        XCTAssertTrue(keyboardNode(.button, label: "Start Dictation", identifier: "dictation", leaf: true, inside: true))
        XCTAssertTrue(keyboardNode(.button, label: "Dock Keyboard", identifier: "dock", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.key, label: "numbers", identifier: "dictation", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.button, label: "?", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.button, label: "AutoFill", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.key, label: "Test", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.staticText, label: "a", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.other, identifier: "predictive", inside: true))
        XCTAssertFalse(keyboardNode(.other, label: "a", inside: true))
        XCTAssertFalse(keyboardNode(.other, placeholder: "a", inside: true))
        // J23 refused a node of the keyboard's size, and an empty value is one that says nothing. Any other still counts.
        for type in [XCUIElement.ElementType.keyboard, .other] {
            XCTAssertTrue(keyboardNode(type, value: "", inside: type == .other))
            for value in [" ", "a", "0", 0, false, ["a"]] as [Any] {
                XCTAssertFalse(keyboardNode(type, value: value, inside: type == .other))
            }
        }
        XCTAssertFalse(keyboardNode(.other, value: "", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.other, label: "a", value: "", inside: true))
        XCTAssertFalse(keyboardNode(.alert, inside: true))
        XCTAssertFalse(keyboardNode(.sheet, inside: true))
        XCTAssertFalse(keyboardNode(.webView, inside: true))
        XCTAssertFalse(keyboardNode(.window, leaf: true, root: true))
        XCTAssertTrue(keyboardNode(.other, leaf: true, inside: true, zeroFrame: true))
        XCTAssertFalse(keyboardNode(.other, leaf: true, zeroFrame: true))
        XCTAssertFalse(keyboardNode(.other, leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.other, title: "a", leaf: true, inside: true, zeroFrame: true))
        XCTAssertFalse(keyboardNode(.other, value: "a", leaf: true, inside: true, zeroFrame: true))
        XCTAssertFalse(keyboardNode(.button, leaf: true, inside: true, zeroFrame: true))
        XCTAssertTrue(keyboardNode(.button, label: "return", identifier: "Return", leaf: true, inside: true))
        XCTAssertTrue(keyboardNode(.key, label: "numbers", identifier: "more", leaf: true, inside: true))
        XCTAssertFalse(keyboardNode(.button, label: "return", identifier: "Go", leaf: true, inside: true))
        for inside in [false, true] {
            XCTAssertFalse(keyboardNode(.other, leaf: true, inside: inside, docked: true))
            XCTAssertFalse(keyboardNode(.other, label: "a", leaf: true, inside: inside, docked: true))
            XCTAssertFalse(keyboardNode(.other, identifier: "a", leaf: true, inside: inside, docked: true))
            XCTAssertFalse(keyboardNode(.staticText, leaf: true, inside: inside, docked: true))
            XCTAssertFalse(keyboardNode(.window, leaf: true, inside: inside, docked: true))
            XCTAssertTrue(keyboardNode(.button, label: "Dictate", identifier: "dictation", leaf: true, inside: inside, docked: true))
            XCTAssertTrue(keyboardNode(.button, label: "Next keyboard", identifier: "Next keyboard", value: "Emoji",
                                       leaf: true, inside: inside, docked: true))
            XCTAssertFalse(keyboardNode(.button, label: "Next keyboard", value: "Unexpected",
                                        leaf: true, inside: inside, docked: true))
            XCTAssertFalse(keyboardNode(.other, leaf: true, inside: inside, named: false))
            XCTAssertFalse(keyboardNode(.staticText, leaf: true, inside: inside, docked: true, named: false))
            XCTAssertFalse(keyboardNode(.key, label: "a", leaf: false, inside: inside, docked: true, named: false))
        }
        XCTAssertFalse(keyboardNode(.button, label: "Dictate", leaf: true))
        XCTAssertFalse(keyboardNode(.key, label: "Dictate", leaf: true, docked: true))
        XCTAssertFalse(keyboardNode(.button, label: "return", leaf: true, docked: true))
        XCTAssertFalse(keyboardNode(.button, label: "a", leaf: true, docked: true))
        XCTAssertTrue(keyboardNode(.button, label: "Unlisted", leaf: true, docked: true, named: false))
        XCTAssertFalse(keyboardNode(.button, label: "Dictate", leaf: true, named: false))
        XCTAssertFalse(keyboardNode(.keyboard, inside: true, named: false))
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
        XCTAssertEqual(TypedHost.screen("Test", marker: "mark")?.parts, [.page, .navigation, .tabs, .marker])
        XCTAssertEqual(TypedHost.screen("demo", marker: "mark")?.parts, [.page, .navigation, .marker])
        XCTAssertNil(TypedHost.screen("Other", marker: "mark"))
        XCTAssertEqual(Self.reported(.null), [-4097, -4097, -4097, -4097])
        XCTAssertTrue(emptyComposer(nil) && emptyComposer("Message PM privately"))
        XCTAssertFalse(emptyComposer(1) || emptyComposer("Unexpected"))
    }

    private enum CaptureStage: Int {
        case settle = 1, before = 2, after = 3, image = 4
    }

    fileprivate enum CaptureGuard: Int {
        case target = 1, foreground = 2, traits = 3, keyboardCount = 4, identity = 5, orientation = 6
        case unstable = 7, geometry = 8, overlay = 9, keyboardShape = 10, keyboardTree = 11
        case editable = 12, value = 13, extraWindow = 14, keyboardWindow = 15, markedWindow = 16
        case windowTarget = 17, hittable = 18, changed = 19, keyboardSnapshot = 20
        case bitmap = 21, rotation = 22, extent = 23, color = 24, upright = 25
        case black = 26, brightness = 27, destination = 28, encoding = 29
        case frameChanged = 30, origin = 31, bounds = 32, targetMoved = 33, enclosure = 34
        case keyMismatch = 35, keyEnclosure = 36, keyBottom = 37, keySymmetry = 38
        case keyWidth = 39, keyHeight = 40, keyOverlap = 41, keyChanged = 42
        case appSnapshot = 43, outsideWindow = 44
    }

    // The live read and the snapshot describe one keyboard, so only @3x rounding may separate them. J22 refused
    // both typed frames here without recording why. A real difference is refused with all four rectangles.
    // J23 showed that a snapshot can also be in the portrait panel's space. The live frame never is, so it judges both.
    private func keyboardFailure(frame: CGRect, settled: CGRect, live: CGRect, snapshot: CGRect,
                                 earlier: CGRect? = nil, target: CGRect, left: Bool = false) -> CaptureGuard? {
        let keys = live.aligned
        let seen = snapshot.keyboard(in: frame, left: left)
        guard keys.matches(seen), earlier.map({ $0.keyboard(in: frame, left: left).matches(seen) }) != false
        else { return .keyMismatch }
        guard settled.aligned.matches(keys) else { return .keyChanged }
        if let reason = keys.dockingFailure(in: frame) { return reason }
        guard target.aligned.maxY <= keys.minY + 1e-8 else { return .keyOverlap }
        return nil
    }

    // A rectangle that is not one is reported as four fixed values, never as a mixture.
    fileprivate static func reported(_ rect: CGRect) -> [Int] {
        let values = [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height]
        guard rect.finiteBounds, values.allSatisfy({ abs($0) <= 4096 }) else { return [-4097, -4097, -4097, -4097] }
        return values.map { Int($0.rounded()) }
    }

    private func ordinal(for name: String) -> Int? {
        switch name {
        case "work-light": return 1
        case "work-wide": return 2
        case "shared-light": return 3
        case "private-light": return 4
        case "shared-dark": return 5
        case "private-dark": return 6
        case "typing-wide": return 7
        case "locked-large": return 8
        case "address-large": return 9
        default: return nil
        }
    }

    @MainActor private func captureScreen(_ name: String, app: XCUIApplication, showing element: XCUIElement,
                                          expected: String, input: String? = nil,
                                          file: StaticString = #filePath, line: UInt = #line) {
        #if targetEnvironment(simulator)
        let begin = ProcessInfo.processInfo.systemUptime
        var finished = false
        @MainActor func finish() {
            guard !finished else { return }
            finished = true
            captureTime += ProcessInfo.processInfo.systemUptime - begin
        }
        defer { finish() }
        let marker = traits(app, expected)
        let wide = expected.hasSuffix("-compact")
        let dark = expected.hasPrefix("dark-")
        guard let ordinal = ordinal(for: name) else {
            finish()
            return XCTFail("Unknown synthetic frame", file: file, line: line)
        }
        var keyReport: [Int]?
        var content: String?
        @MainActor func missing(_ stage: CaptureStage, _ reason: CaptureGuard) {
            if let keyReport {
                let values = keyReport.map { String($0) }.joined(separator: ",")
                NSLog("%@", "RWKEY:\(ordinal):\(stage.rawValue):\(reason.rawValue):" + values)
                if let walk { NSLog("%@", "RWNODE:\(ordinal):\(stage.rawValue):" + walk) }
                if let content { NSLog("%@", "RWBOARD:\(ordinal):\(stage.rawValue):" + content) }
            }
            // Only the final refusal travels over the UI diagnostic stream.
            NSLog("%@", "RWCAP:\(ordinal):\(stage.rawValue):\(reason.rawValue)")
            if [.extraWindow, .keyboardWindow].contains(reason), let windowReport {
                NSLog("%@", "RWROOT:\(ordinal):\(stage.rawValue):" + windowReport)
            }
            let previous = continueAfterFailure
            continueAfterFailure = true
            finish()
            failOnce("Synthetic frame unavailable", file: file, line: line)
            continueAfterFailure = previous
        }
        guard element.exists, let subject = try? element.snapshot() else { return missing(.settle, .target) }
        var sample: (CGRect, CGRect, CGRect, CGRect?)?
        var refusal = CaptureGuard.unstable
        guard stable(timeout: 5, {
            sample = nil
            guard app.state == .runningForeground else { refusal = .foreground; return nil }
            guard let mark = try? marker.snapshot() else { refusal = .traits; return nil }
            guard let current = try? element.snapshot() else { refusal = .target; return nil }
            guard app.keyboards.count == (input == nil ? 0 : 1) else { refusal = .keyboardCount; return nil }
            guard current.elementType == subject.elementType, current.identifier == subject.identifier,
                  current.label == subject.label else { refusal = .identity; return nil }
            let bounds = app.frame.aligned
            guard XCUIDevice.shared.orientation == (wide ? .landscapeLeft : .portrait),
                  wide ? bounds.width > bounds.height : bounds.height > bounds.width
            else { refusal = .orientation; return nil }
            // The keyboard may have closed since the count. The wait then reads both again.
            let board = input == nil ? nil : self.seen(app.keyboards.element, as: .keyboard)?.keyboard(in: bounds, left: wide)
            guard input == nil || board != nil else { refusal = .keyboardCount; return nil }
            let frames = (bounds, mark.frame.aligned, current.frame.aligned, board)
            guard frames.1.usable else { refusal = .traits; return nil }
            let values = [frames.0, frames.1, frames.2, frames.3].compactMap { $0 }
            guard values.allSatisfy(\.usable) else { refusal = .geometry; return nil }
            refusal = .unstable
            sample = frames
            return values
        }), let (frame, anchor, target, keys) = sample else { return missing(.settle, refusal) }
        let scale = Panel.scale
        let markerID = "fixture-traits-" + expected
        let area = KeyboardArea(app: frame, keys: keys ?? .null, left: wide)
        let expectedKeys = input == nil ? 0 : 1
        let fieldCount = input != nil || subject.identifier == "composer" ? 1 : 0
        var keySnapshot: CGRect?
        var liveKeys = 0

        @MainActor func owned() -> CaptureGuard? {
            guard app.state == .runningForeground else { return .foreground }
            guard frame.encloses(anchor), frame == liveFrame(app) else { return .frameChanged }
            guard frame.origin == .zero else { return .origin }
            guard frame.size == Panel.size(wide: wide) else { return .bounds }
            guard XCUIDevice.shared.orientation == (wide ? .landscapeLeft : .portrait) else { return .orientation }
            guard app.alerts.count == 0, app.sheets.count == 0, app.popovers.count == 0,
                  app.menus.count == 0, app.secureTextFields.count == 0, app.webViews.count == 0 else { return .overlay }
            guard app.descendants(matching: .any).matching(identifier: markerID).count == 1 else { return .traits }
            guard let current = try? element.snapshot(), current.elementType == subject.elementType,
                  current.identifier == subject.identifier, current.label == subject.label else { return .identity }
            guard target.matches(current.frame.aligned) else { return .targetMoved }
            guard frame.encloses(target) else { return .enclosure }
            guard app.keyboards.count == expectedKeys else { return .keyboardCount }
            if let input {
                let keyboard = app.keyboards.element
                guard let keys, let tree = try? keyboard.snapshot(), tree.elementType == .keyboard
                else { return .keyboardSnapshot }
                let live = liveFrame(keyboard)
                walk = nil
                if let reason = keyboardFailure(frame: frame, settled: keys, live: live, snapshot: tree.frame,
                                                earlier: keySnapshot, target: target, left: wide) {
                    return keyFailure(reason, live, tree.frame, target)
                }
                keySnapshot = tree.frame
                let liveKeyCount = keyboard.keys.count
                var refused = CGRect.null
                var bare = Dock()
                guard liveKeyCount >= 26, keyboardOnly(tree, in: area, expectedKeys: liveKeyCount, whole: false,
                                                       dock: &bare, refused: &refused) else {
                    content = census(tree, in: area)
                    return keyFailure(.keyboardTree, live, tree.frame, refused)
                }
                liveKeys = liveKeyCount
                guard input == "Test" || input == "demo" else { return .value }
            }
            guard app.textFields.count + app.textViews.count + app.searchFields.count == fieldCount else { return .editable }
            var page: XCUIElement?
            var keyCount = 0
            var surfaces = [(tree: XCUIElementSnapshot, keyboard: CGRect?, keys: Int)]()
            let windows = app.windows.allElementsBoundByIndex
            // Only an editing screen may have a third window, and `judge` says what it may be.
            var roles = Array(repeating: WindowRole.unread, count: windows.count)
            walk = nil
            tellWindows(roles)
            guard windows.count == app.windows.count, (1...(input == nil ? 2 : 3)).contains(windows.count) else {
                // Nothing is accepted any more, so these reads only say what the first four windows are.
                for (index, window) in windows.enumerated().prefix(4) {
                    if let tree = try? window.snapshot() { roles[index] = Self.role(of: tree) { $0.identifier == markerID } }
                }
                tellWindows(roles)
                return .extraWindow
            }
            for (index, window) in windows.enumerated() {
                guard let tree = try? window.snapshot(), tree.elementType == .window, let nodes = descendants(tree)
                else { return .extraWindow }
                roles[index] = Self.role(of: tree) { $0.identifier == markerID }
                tellWindows(roles)
                let live = liveFrame(window)
                let boards = nodes.filter { $0.elementType == .keyboard }.count
                // A window that does not hold the page may be in the panel's space as well.
                let turns = wide && input != nil && !nodes.contains { $0.identifier == markerID }
                guard tree.frame.aligned.matches(live) || (turns && tree.frame.turnedLeft(in: frame).matches(live)) else {
                    walk = walkReport(.outside, tree, depth: 0, turned: false, counts: [0, 0, 0])
                    tellWindows(roles, at: index + 1, frame: tree.frame)
                    return .extraWindow
                }
                guard boards == window.keyboards.count else { return .keyboardWindow }
                keyCount += boards
                guard keyCount <= expectedKeys else { return .keyboardCount }
                let keyboard = window.keyboards.element
                let board = boards == 0 ? nil : liveFrame(keyboard)
                // Without a frame the keyboard has left since its count. `judge` refuses that, and nothing more is asked of it.
                surfaces.append((tree, board, board?.usable == true ? keyboard.keys.count : 0))
                if nodes.contains(where: { $0.identifier == markerID }) { page = window }
            }
            if let reason = judge(surfaces) { return reason }
            guard page?.descendants(matching: subject.elementType).matching(
                NSPredicate(format: "identifier == %@ AND label == %@", subject.identifier, subject.label)).count == 1
            else { return .windowTarget }
            guard app.keyboards.count == expectedKeys else { return .keyboardCount }
            guard live({ element.isHittable }) == true, let final = try? element.snapshot(), target.matches(final.frame.aligned)
            else { return .hittable }
            guard app.state == .runningForeground && frame == liveFrame(app) else { return .changed }
            return nil
        }

        func keyFailure(_ reason: CaptureGuard, _ live: CGRect, _ snapshot: CGRect, _ subject: CGRect) -> CaptureGuard {
            keyReport = [frame, live, snapshot, subject].flatMap(Self.reported)
            return reason
        }

        // Rules on every window of the app from trees that have already been read. It reads nothing itself, so the
        // same rules hold right before and right after the shot.
        @MainActor func judge(_ surfaces: [(tree: XCUIElementSnapshot, keyboard: CGRect?, keys: Int)]) -> CaptureGuard? {
            var found = false
            var keyCount = 0
            var dock = Dock()
            let trees = surfaces.map { $0.tree }
            let roles = trees.map { Self.role(of: $0) { $0.identifier == markerID } }
            walk = nil
            tellWindows(roles)
            // The third window comes first, so that its dock buttons count when the keyboard asks for one.
            let extra = roles.firstIndex(of: .other)
            if input != nil, let extra {
                var refused = CGRect.null
                guard Self.isEditing(trees, roles), layerOnly(trees[extra], in: area, dock: &dock, refused: &refused) else {
                    tellWindows(roles, at: walk == nil ? 0 : extra + 1, frame: refused)
                    return .extraWindow
                }
            }
            for (index, (tree, live, count)) in surfaces.enumerated() where input == nil || index != extra {
                guard let nodes = descendants(tree) else { return .extraWindow }
                let forbidden: [XCUIElement.ElementType] = [.alert, .sheet, .popover, .menu, .secureTextField, .webView]
                guard !nodes.contains(where: { forbidden.contains($0.elementType) }) else { return .overlay }
                let marks = nodes.filter { $0.identifier == markerID }
                let snapshotKeys = nodes.filter { $0.elementType == .keyboard }
                keyCount += snapshotKeys.count
                guard keyCount <= expectedKeys else { return .keyboardCount }
                var refused = CGRect.null
                if let keyboard = snapshotKeys.first {
                    guard let keys, let live else { return .keyboardCount }
                    walk = nil
                    if let reason = keyboardFailure(frame: frame, settled: keys, live: live, snapshot: keyboard.frame,
                                                    earlier: keySnapshot, target: target, left: wide) {
                        return keyFailure(reason, live, keyboard.frame, target)
                    }
                    var bare = Dock()
                    guard count == liveKeys, keyboardOnly(keyboard, in: area, expectedKeys: liveKeys, whole: false,
                                                          dock: &bare, refused: &refused) else {
                        content = census(keyboard, in: area)
                        return keyFailure(.keyboardTree, live, keyboard.frame, refused)
                    }
                }
                if marks.isEmpty {
                    guard input != nil, let keys, snapshotKeys.count == 1 else { return .keyboardWindow }
                    guard keyboardOnly(tree, in: area, expectedKeys: liveKeys, dock: &dock, refused: &refused) else {
                        tellWindows(roles, at: index + 1, frame: refused)
                        return keyFailure(.keyboardWindow, keys, snapshotKeys[0].frame, refused)
                    }
                    continue
                }
                guard !found, marks.count == 1, tree.frame.aligned == frame, marks[0].frame.aligned.matches(anchor),
                      marks[0].label == "Offline display" else { return .markedWindow }
                if let input, let keys, let keySnapshot {
                    refused = tree.frame
                    guard let host = TypedHost.screen(input, marker: markerID),
                          keyboardOnly(tree, in: area, expectedKeys: liveKeys, host: host, dock: &dock, refused: &refused) else {
                        tellWindows(roles, at: index + 1, frame: refused)
                        return keyFailure(.keyboardWindow, keys, keySnapshot, refused)
                    }
                }
                let targets = nodes.filter {
                    $0.elementType == subject.elementType && $0.identifier == subject.identifier && $0.label == subject.label
                }
                guard targets.count == 1, target.matches(targets[0].frame.aligned) else { return .windowTarget }
                let editable = nodes.filter { [XCUIElement.ElementType.textField, .textView, .searchField].contains($0.elementType) }
                guard editable.count == fieldCount else { return .editable }
                if fieldCount == 1 {
                    let expectedField = input == "demo" ? "origin" : "composer"
                    guard editable[0].identifier == expectedField, nodes.filter({ $0.identifier == expectedField }).count == 1
                    else { return .editable }
                    if let input {
                        guard editable[0].value as? String == input else { return .value }
                    } else if !emptyComposer(editable[0].value) { return .value }
                }
                found = true
            }
            guard found else { return .markedWindow }
            guard keyCount == expectedKeys else { return .keyboardCount }
            // What overhangs the keys covers the target as they do.
            if let keys, let keySnapshot, target.maxY > covering(keys, in: trees, app: frame, left: wide).minY + 1e-8 {
                return keyFailure(.keyOverlap, keys, keySnapshot, target)
            }
            return nil
        }

        // The reads in `owned` follow one another, so a surface can come and go between them. One tree of the whole app
        // shows every window at one moment. It cannot show what the system draws over the app.
        @MainActor func bracket(_ tree: XCUIElementSnapshot?) -> CaptureGuard? {
            guard let tree, tree.elementType == .application, let nodes = descendants(tree) else { return .appSnapshot }
            guard tree.frame.aligned == frame else { return .changed }
            let windows = tree.children
            guard windows.allSatisfy({ $0.elementType == .window }) else { return .outsideWindow }
            guard (1...(input == nil ? 2 : 3)).contains(windows.count),
                  nodes.filter({ $0.elementType == .window }).count == windows.count else {
                walk = nil
                tellWindows(windows.map { Self.role(of: $0) { $0.identifier == markerID } })
                return .extraWindow
            }
            return judge(windows.map { ($0, keys, liveKeys) })
        }

        if let reason = owned() { return missing(.before, reason) }
        // The last read before the shot and the first one after it are whole trees. Nothing is read between them.
        if let reason = bracket(try? app.snapshot()) { return missing(.before, reason) }
        let image = XCUIScreen.main.screenshot().image
        if let reason = bracket(try? app.snapshot()) { return missing(.after, reason) }
        if let reason = owned() { return missing(.after, reason) }
        guard let raw = image.cgImage else { return missing(.image, .bitmap) }
        let swapped: Bool
        switch image.imageOrientation {
        case .up, .down: swapped = false
        case .left, .right: swapped = true
        default: return missing(.image, .rotation)
        }
        let pixels = CGSize(width: swapped ? raw.height : raw.width, height: swapped ? raw.width : raw.height)
        guard Panel.accepts(frame, wide: wide, pixels: pixels) else { return missing(.image, .extent) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let upright = UIGraphicsImageRenderer(size: pixels, format: format).image { _ in
            UIImage(cgImage: raw, scale: 1, orientation: image.imageOrientation).draw(at: .zero)
        }
        guard let source = upright.cgImage, source.width == Int(pixels.width), source.height == Int(pixels.height)
        else { return missing(.image, .extent) }
        // Use a fresh opaque sRGB buffer at native extent. Never forward source properties.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return missing(.image, .color) }
        context.draw(source, in: CGRect(origin: .zero, size: pixels))
        guard let bitmap = context.makeImage() else { return missing(.image, .color) }
        guard uprightMarker(bitmap, anchor: anchor, scale: scale) else { return missing(.image, .upright) }
        if let reason = coverageFailure(bitmap, dark: dark) { return missing(.image, reason) }
        // The buffer that `bitmap` was just made from. Nothing has been drawn since. The pointer does not keep the context,
        // and so its memory, until the last byte has been read.
        var held = false
        let encoded: Data? = withExtendedLifetime(context) {
            guard let bytes = context.data else { return nil }
            held = true
            return png(bytes, width: context.width, height: context.height, stride: context.bytesPerRow)
        }
        guard let data = encoded else { return missing(.image, held ? .encoding : .destination) }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        #else
        XCTFail("Simulator required", file: file, line: line)
        #endif
    }

    // J23 refused a chunk in every frame it got from ImageIO, and did not say which. This writes the image itself: the
    // size, the sRGB name, one compressed run of plain RGB rows from the top, and the end. The source holds four bytes a
    // pixel, and its fourth is not used.
    private func png(_ source: UnsafeRawPointer, width: Int, height: Int, stride: Int) -> Data? {
        guard (1...4096).contains(width), (1...4096).contains(height), stride >= 4 * width else { return nil }
        var rows = Data(count: height * (3 * width + 1))
        var low = 1, high = 0
        rows.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard var out = buffer.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                var pixel = source.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                // Each row starts with filter 0. That byte adds nothing to the first sum of the checksum.
                out += 1
                high &+= low
                for _ in 0..<width {
                    for channel in 0..<3 {
                        let value = pixel[channel]
                        out[channel] = value
                        low &+= Int(value)
                        high &+= low
                    }
                    out += 3
                    pixel += 4
                }
                (low, high) = (low % 65_521, high % 65_521)
            }
        }
        // COMPRESSION_ZLIB is documented as one raw DEFLATE run (RFC 1951). The two bytes before it and the checksum after
        // it are ours. Reading it back with the same library would accept any other form as well. The driver's reader does
        // not. Rows that do not compress grow by a few bytes for each stored block. More than fits here gives zero.
        var packed = Data(count: rows.count + rows.count / 64 + 1024)
        let size = packed.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            rows.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> Int in
                guard let to = output.bindMemory(to: UInt8.self).baseAddress,
                      let from = input.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(to, output.count, from, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard (1...packed.count).contains(size) else { return nil }
        func word(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        let table = (0..<256).map { (index: Int) -> UInt32 in
            var entry = UInt32(index)
            for _ in 0..<8 { entry = entry & 1 == 1 ? 0xEDB8_8320 ^ (entry >> 1) : entry >> 1 }
            return entry
        }
        func chunk(_ name: String, _ body: Data) -> Data {
            let part = Data(name.utf8) + body
            var sum = UInt32.max
            for byte in part { sum = table[Int((sum ^ UInt32(byte)) & 255)] ^ (sum >> 8) }
            return word(UInt32(body.count)) + part + word(~sum)
        }
        var file = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        file += chunk("IHDR", word(UInt32(width)) + word(UInt32(height)) + Data([8, 2, 0, 0, 0]))
        file += chunk("sRGB", Data([0]))
        file += chunk("IDAT", Data([0x78, 0x5E]) + packed.prefix(size) + word(UInt32(high << 16 | low)))
        file += chunk("IEND", Data())
        return file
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

    private func coverageFailure(_ image: CGImage, dark: Bool) -> CaptureGuard? {
        // Sample both halves of each axis. A rotated crop can leave an entire band black.
        var rgba = [UInt8](repeating: 0, count: 64 * 64 * 4)
        return rgba.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 64, height: 64, bitsPerComponent: 8,
                                          bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return .color }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
            var empty = [0, 0, 0, 0]
            var bright = 0
            for i in 0..<4096 {
                let light = Int(buffer[i * 4]) + Int(buffer[i * 4 + 1]) + Int(buffer[i * 4 + 2])
                if light < 24 { empty[(i / 2048) * 2 + (i % 64) / 32] += 1 }
                if light > 630 { bright += 1 }
            }
            guard empty.allSatisfy({ $0 < 280 }) else { return .black }
            return (dark ? bright < 900 : bright > 900) ? nil : .brightness
        }
    }

    @MainActor private func checkTarget(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 5), file: file, line: line)
        XCTAssertTrue(element.frame.targetSized, file: file, line: line)
    }

    private struct Layout {
        let app, page, field, keys, tab, nav: CGRect
        // The keys and what overhangs them. Without a tree that is the keys alone.
        let cover: CGRect

        // Live reads and snapshots both end up here, so both are put on the same grid.
        init(app: CGRect, page: CGRect, field: CGRect, keys: CGRect, tab: CGRect, nav: CGRect, left: Bool = false,
             cover: CGRect? = nil) {
            (self.app, self.page, self.field) = (app.aligned, page.aligned, field.aligned)
            (self.keys, self.tab, self.nav) = (keys.keyboard(in: app.aligned, left: left), tab.aligned, nav.aligned)
            self.cover = cover ?? self.keys
        }

        var viewport: CGRect { page.visible(in: app, nav: nav, tab: tab, keys: cover) }

        var containerMeasured: Bool { [app, page, keys, tab, nav].allSatisfy(\.usable) }
        var measurable: Bool { containerMeasured && field.usable }
        var consistent: Bool { containerConsistent && field.usable }

        func matches(_ other: Layout) -> Bool {
            app.matches(other.app) && page.matches(other.page)
                && (field.usable ? field.matches(other.field) : field.sameBounds(other.field))
                && keys.matches(other.keys) && cover.matches(other.cover) && tab.matches(other.tab) && nav.matches(other.nav)
        }

        var containerConsistent: Bool {
            containerMeasured && app.width > app.height
                && app.encloses(page) && keys.docked(in: app) && app.encloses(nav) && app.encloses(tab)
                && nav.maxY <= tab.minY && nav.maxY <= keys.minY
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

    private func assertRevealPolling() {
        let phone = CGRect(x: 0, y: 0, width: 402, height: 874)
        let header = CGRect(x: 0, y: 0, width: 402, height: 98)
        let tab = CGRect(x: 0, y: 791, width: 402, height: 83)
        let bars = phone.visible(in: phone, nav: header, tab: tab, keys: nil)
        let transientKeys = CGRect(x: 0, y: 680, width: 402, height: 314)
        let blocked = phone.visible(in: phone, nav: header, tab: nil, keys: transientKeys)
        let code = CGRect(x: 16, y: 400, width: 370, height: 48)
        let lower = CGRect(x: 16, y: 800, width: 370, height: 48)
        let rest = CGRect(x: 16, y: 500, width: 370, height: 48)
        let upper = CGRect(x: 16, y: 40, width: 370, height: 48)
        var poll = RevealPoll()
        var decision = RevealStep.invalid
        func tick(_ ms: Int, _ target: CGRect?, hit: Bool = true, afterDrag: Bool = true, clip: CGRect? = nil) -> Bool {
            let visible = clip ?? (afterDrag ? bars : phone.visible(in: phone, nav: header, tab: nil, keys: nil))
            let current = visible.usable ? target : nil
            let hits = current != nil && hit
            decision = RevealStep.next(frame: current, viewport: visible, hittable: hits, swipes: afterDrag ? 1 : 0,
                                       previous: afterDrag ? (lower, bars) : nil)
            let sample = RevealPoll.Sample(scroll: phone, window: phone, viewport: visible,
                                           target: current, hittable: hits, step: decision)
            return poll.observe(sample, afterDrag: afterDrag, elapsed: .milliseconds(ms))
        }
        XCTAssertFalse(tick(0, code, afterDrag: false, clip: blocked))
        XCTAssertFalse(poll.covered)
        XCTAssertTrue(tick(75, code, afterDrag: false))
        XCTAssertEqual(decision, .ready)
        poll = RevealPoll()
        XCTAssertFalse(tick(0, code, afterDrag: false, clip: blocked))
        XCTAssertFalse(tick(2_000, code, afterDrag: false, clip: blocked))
        XCTAssertFalse(poll.covered)
        XCTAssertTrue(tick(0, lower, afterDrag: false, clip: phone))
        poll = RevealPoll()
        XCTAssertFalse(tick(0, lower))
        XCTAssertEqual(decision, .stalled)
        XCTAssertFalse(tick(75, rest))
        XCTAssertFalse(tick(299, rest))
        XCTAssertTrue(tick(300, rest))
        XCTAssertEqual(decision, .ready)
        poll = RevealPoll()
        XCTAssertFalse(tick(0, rest))
        XCTAssertFalse(tick(150, upper))
        XCTAssertFalse(tick(225, upper))
        XCTAssertTrue(tick(375, upper))
        XCTAssertEqual(decision, .down)
        poll = RevealPoll()
        XCTAssertFalse(tick(0, lower))
        XCTAssertTrue(tick(225, lower))
        XCTAssertEqual(decision, .stalled)
        poll = RevealPoll()
        XCTAssertFalse(tick(0, rest))
        XCTAssertFalse(tick(150, rest, clip: blocked))
        XCTAssertFalse(tick(225, rest))
        XCTAssertFalse(tick(375, rest, clip: phone))
        XCTAssertFalse(tick(450, rest, clip: phone))
        XCTAssertTrue(tick(600, rest, clip: phone))
        poll = RevealPoll()
        XCTAssertFalse(tick(0, nil))
        XCTAssertTrue(tick(225, nil))
        XCTAssertEqual(decision, .missing)
        poll = RevealPoll()
        XCTAssertFalse(tick(0, nil))
        XCTAssertFalse(tick(150, rest))
        XCTAssertFalse(tick(225, rest))
        XCTAssertTrue(tick(375, rest))
        poll = RevealPoll()
        XCTAssertFalse(tick(0, rest, hit: false))
        XCTAssertFalse(tick(225, rest, hit: false))
        XCTAssertTrue(poll.covered)
        XCTAssertFalse(tick(2_000, rest))
        XCTAssertFalse(poll.covered)
        poll = RevealPoll()
        XCTAssertFalse(tick(1_800, rest))
        XCTAssertFalse(tick(2_025, rest))
        poll = RevealPoll()
        for ms in stride(from: 0, through: 2_000, by: 75) {
            XCTAssertFalse(tick(ms, rest.offsetBy(dx: 0, dy: CGFloat(ms) / 100)))
        }
        XCTAssertFalse(poll.covered)

        let landscape = CGRect(x: 0, y: 78, width: 874, height: 272)
        let clippedField = CGRect(x: 88, y: 402, width: 698, height: 0)
        func fieldStep(_ y: CGFloat, _ height: CGFloat, x: CGFloat = 88, width: CGFloat = 698) -> RevealStep {
            RevealStep.next(frame: CGRect(x: x, y: y, width: width, height: height),
                            viewport: landscape, hittable: true, swipes: 0)
        }
        XCTAssertEqual(fieldStep(402, 0), .up)
        XCTAssertEqual(fieldStep(350, 0), .up)
        XCTAssertEqual(fieldStep(78, 0), .down)
        XCTAssertEqual(fieldStep(42, 0), .down)
        XCTAssertEqual(fieldStep(77, 22), .down)
        XCTAssertEqual(fieldStep(329, 22), .up)
        XCTAssertEqual(fieldStep(78, 22), .ready)
        XCTAssertEqual(fieldStep(328, 22), .ready)
        XCTAssertEqual(fieldStep(200, 0), .invalid)
        XCTAssertEqual(fieldStep(402, 0, width: 0), .invalid)
        XCTAssertEqual(fieldStep(402, -1), .invalid)
        XCTAssertEqual(fieldStep(.nan, 0), .invalid)
        XCTAssertEqual(fieldStep(.infinity, 0), .invalid)
        XCTAssertEqual(fieldStep(402, 0, x: -1), .horizontal)
        XCTAssertEqual(fieldStep(402, 0, width: 875), .oversized)
        XCTAssertEqual(RevealStep.next(frame: clippedField, viewport: landscape, hittable: false, swipes: 1,
                                       previous: (clippedField, landscape)), .stalled)
        XCTAssertEqual(RevealStep.next(frame: clippedField, viewport: landscape, hittable: true, swipes: 4), .exhausted)

        let personal = CGRect(x: 0, y: 194, width: 402, height: 597)
        for page in [personal, phone] {
            let visible = page.visible(in: phone, nav: header, tab: tab, keys: nil)
            for direction in [RevealStep.up, .down] {
                let y: CGFloat = direction == .up ? (page == personal ? 690 : 720) : visible.minY + 12
                let row = CGRect(x: 16, y: y, width: 370, height: 48)
                XCTAssertEqual(RevealStep.next(frame: row, viewport: visible, hittable: false,
                                               swipes: 0, fallback: true), direction)
                let lane = DragTrack.make(scroll: page, viewport: visible, window: phone,
                                          editor: nil, controls: [row], covered: direction)
                XCTAssertGreaterThanOrEqual((lane?.bottom ?? 0) - (lane?.top ?? 0), 32)
                if direction == .up {
                    XCTAssertLessThan(lane?.bottom ?? .infinity, visible.midY)
                } else {
                    XCTAssertGreaterThan(lane?.top ?? 0, visible.midY)
                }
                let obstruction = CGRect(x: 0, y: direction == .up ? visible.minY : visible.midY,
                                         width: 402, height: visible.height / 2)
                XCTAssertNil(DragTrack.make(scroll: page, viewport: visible, window: phone,
                                            editor: nil, controls: [obstruction], covered: direction))
                XCTAssertNil(DragTrack.make(scroll: obstruction, viewport: visible, window: phone,
                                            editor: nil, controls: [], covered: direction))
            }
        }
    }

    private func assertKeyboardArea(landscape: KeyboardArea, portrait: KeyboardArea) {
        let third: CGFloat = 1.0 / 3
        XCTAssertFalse(landscape.needsDock)
        XCTAssertTrue(portrait.needsDock)
        for (area, buttons) in [(landscape, [CGRect(x: 0, y: 360, width: 75, height: 40), CGRect(x: 799, y: 360, width: 75, height: 40)]),
                                (portrait, [CGRect(x: 0, y: 799, width: 75, height: 40), CGRect(x: 322, y: 799, width: 80, height: 75)])] {
            for button in buttons {
                XCTAssertTrue(area.allowsDock(button))
                XCTAssertFalse(area.allowsDock(button.insetBy(dx: -third, dy: 0)))
                XCTAssertFalse(area.allowsDock(CGRect(x: button.minX, y: button.minY, width: button.width, height: 0)))
            }
            let above = CGRect(x: 0, y: area.keys.minY - 40, width: 75, height: 40)
            for refused in [above, area.keys, area.app, .zero, .null, .infinite, CGRect(x: 0, y: CGFloat.nan, width: 75, height: 40)] {
                XCTAssertFalse(area.allowsDock(refused))
            }
            let row = CGRect(x: area.keys.minX, y: area.keys.maxY - 40, width: area.keys.width / 2, height: 40)
            XCTAssertTrue(area.allowsKey(row))
            for refused in [area.keys, row.insetBy(dx: -area.keys.width / 4, dy: 0), row.offsetBy(dx: 0, dy: third),
                            row.insetBy(dx: 0, dy: -20), .zero, .null] {
                XCTAssertFalse(area.allowsKey(refused))
            }
        }
        XCTAssertFalse(landscape.allowsDock(CGRect(x: 0, y: 238, width: 75, height: 164)))
        XCTAssertFalse(portrait.allowsDock(CGRect(x: 0, y: 799, width: 402, height: 75)))
        XCTAssertFalse(KeyboardArea(app: landscape.app, keys: .null).allowsDock(CGRect(x: 0, y: 360, width: 75, height: 40)))
        for refused in [CGRect.null, .infinite, CGRect(x: 0, y: 0, width: 5000, height: 1), CGRect(x: 0, y: 0, width: -1, height: 4),
                        CGRect(x: 0, y: CGFloat.nan, width: 1, height: 1)] {
            XCTAssertEqual(Self.reported(refused), [-4097, -4097, -4097, -4097])
        }
        XCTAssertEqual(Self.reported(.zero), [0, 0, 0, 0])
        XCTAssertEqual(Self.reported(landscape.keys), [75, 238, 724, 162])
    }

    private func assertGeometryBoundaries() {
        assertRevealPolling()
        assertCaptureBoundaries()
        for rotated in [false, true] {
            let panel = CGRect(origin: .zero, size: rotated ? CGSize(width: 874, height: 402) : CGSize(width: 402, height: 874))
            let pixels = CGSize(width: panel.width * 3, height: panel.height * 3)
            XCTAssertTrue(Panel.accepts(panel, wide: rotated, pixels: pixels))
            XCTAssertFalse(Panel.accepts(panel, wide: !rotated, pixels: pixels))
            for delta: CGFloat in [-1, 1, 0.25, .infinity, .nan] {
                XCTAssertFalse(Panel.accepts(panel, wide: rotated, pixels: CGSize(width: pixels.width + delta, height: pixels.height)))
                XCTAssertFalse(Panel.accepts(panel, wide: rotated, pixels: CGSize(width: pixels.width, height: pixels.height + delta)))
                XCTAssertFalse(Panel.accepts(panel.offsetBy(dx: delta, dy: 0), wide: rotated, pixels: pixels))
                XCTAssertFalse(Panel.accepts(panel.insetBy(dx: 0, dy: delta), wide: rotated, pixels: pixels))
            }
            XCTAssertFalse(Panel.accepts(panel, wide: rotated, pixels: CGSize(width: panel.width * 2, height: panel.height * 2)))
            XCTAssertFalse(Panel.accepts(CGRect(x: 0, y: 0, width: pixels.width / 2, height: pixels.height / 2),
                                         wide: rotated, pixels: pixels))
            XCTAssertFalse(Panel.accepts(.zero, wide: rotated, pixels: pixels))
        }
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
        XCTAssertTrue(keys.docked(in: window))
        let landscape = CGRect(x: 0, y: 0, width: 874, height: 402)
        let inset = CGRect(x: 75, y: 238, width: 724, height: 162)
        let text = CGRect(x: 88, y: 167, width: 698, height: 22)
        let layout = Layout(app: landscape, page: landscape, field: text, keys: inset,
                            tab: CGRect(x: 0, y: 350, width: 874, height: 52),
                            nav: CGRect(x: 0, y: 0, width: 874, height: 78))
        XCTAssertTrue(layout.consistent)
        XCTAssertNil(keyboardFailure(frame: landscape, settled: inset, live: inset, snapshot: inset, target: text))
        XCTAssertEqual(keyboardFailure(frame: landscape, settled: inset, live: inset,
                                       snapshot: inset.offsetBy(dx: third, dy: 0), earlier: inset, target: text), .keyMismatch)
        // J23's two readings of one keyboard. Only the turn of landscapeLeft joins them, and only in a landscape app.
        let raw = CGRect(x: 2, y: 75, width: 162, height: 724)
        XCTAssertEqual(raw.turnedLeft(in: landscape), inset)
        XCTAssertEqual(raw.keyboard(in: landscape, left: true), inset)
        XCTAssertEqual(raw.keyboard(in: landscape, left: false), raw)
        XCTAssertEqual(inset.keyboard(in: landscape, left: true), inset)
        XCTAssertNil(keyboardFailure(frame: landscape, settled: inset, live: inset, snapshot: raw, earlier: raw,
                                     target: text, left: true))
        XCTAssertEqual(keyboardFailure(frame: landscape, settled: inset, live: inset, snapshot: raw, target: text), .keyMismatch)
        XCTAssertEqual(keyboardFailure(frame: landscape, settled: inset, live: raw, snapshot: raw, target: text, left: true),
                       .keyMismatch)
        // A pixel off, the turn of landscapeRight, and frames that are no portrait panel's.
        for other in [raw.offsetBy(dx: third, dy: 0), raw.offsetBy(dx: 0, dy: third),
                      CGRect(x: 238, y: 75, width: 162, height: 724), CGRect(x: 75, y: 2, width: 724, height: 162),
                      raw.offsetBy(dx: -4, dy: 0), CGRect(x: 2, y: CGFloat.nan, width: 162, height: 724), .null, .infinite] {
            XCTAssertEqual(keyboardFailure(frame: landscape, settled: inset, live: inset, snapshot: other, target: text,
                                           left: true), .keyMismatch)
        }
        // Rounding is the only difference allowed between the two sources.
        let phone = CGRect(x: 0, y: 0, width: 402, height: 874)
        XCTAssertTrue(raw.turnedLeft(in: phone).isNull)
        // Rows of 220 pt can leave no usual lane on a portrait page. Then the drag starts nearer an end of the page, and
        // failing that it uses the page's own margin. It is never longer than usual, and Send never gets one.
        let shown = CGRect(x: 0, y: 103, width: 402, height: 688)
        func lane(_ top: CGFloat, _ bottom: CGFloat, from x: CGFloat = 16, editor: CGRect? = nil) -> DragTrack? {
            DragTrack.make(scroll: phone, viewport: shown, window: phone, editor: editor,
                           controls: [CGRect(x: x, y: top, width: 402 - 2 * x, height: bottom - top)])
        }
        XCTAssertEqual(lane(210, 710).map { [$0.x, $0.top, $0.bottom] }, [374, 131, 206])
        XCTAssertEqual(lane(160, 740)?.x, 8)
        XCTAssertEqual(lane(160, 740)?.length ?? 0, 0.64 * shown.height, accuracy: 1e-8)
        XCTAssertNil(lane(160, 740, from: 0))
        XCTAssertNil(lane(160, 740, editor: CGRect(x: 100, y: 300, width: 200, height: 44)))
        let upright = CGRect(x: 0, y: 583, width: 402, height: 216)
        for (screen, board, subject) in [(landscape, inset, text), (phone, upright, CGRect(x: 16, y: 410, width: 370, height: 98))] {
            for (dx, dy) in [(1e-5, 0), (-1e-5, 0), (0, 1e-5), (0, -1e-5)] as [(CGFloat, CGFloat)] {
                let rough = board.offsetBy(dx: dx, dy: dy)
                XCTAssertNil(keyboardFailure(frame: screen, settled: board, live: board, snapshot: rough, target: subject))
                XCTAssertNil(keyboardFailure(frame: screen, settled: rough, live: rough, snapshot: board,
                                             earlier: rough, target: subject.offsetBy(dx: dx, dy: dy)))
            }
            for (dx, dy) in [(third, 0), (-third, 0), (0, third), (0, -third)] {
                let pixel = board.offsetBy(dx: dx, dy: dy)
                XCTAssertEqual(keyboardFailure(frame: screen, settled: board, live: board, snapshot: pixel, target: subject), .keyMismatch)
                XCTAssertEqual(keyboardFailure(frame: screen, settled: board, live: pixel, snapshot: pixel, target: subject), .keyChanged)
            }
            for clipped in [board.insetBy(dx: 0, dy: third), board.insetBy(dx: third, dy: 0), .zero, .null, .infinite,
                            CGRect(x: board.minX, y: board.minY, width: board.width, height: 0),
                            CGRect(x: board.minX, y: CGFloat.nan, width: board.width, height: board.height)] {
                XCTAssertEqual(keyboardFailure(frame: screen, settled: board, live: board, snapshot: clipped, target: subject), .keyMismatch)
            }
        }
        for (screen, board, other, subject) in [
            (landscape, inset, CGRect(x: 0, y: 226, width: 874, height: 176), text),
            (landscape, inset, CGRect(x: 0, y: 189, width: 874, height: 213), text),
            (phone, CGRect(x: 0, y: 610, width: 402, height: 177), CGRect(x: 0, y: 306, width: 402, height: 568),
             CGRect(x: 16, y: 200, width: 370, height: 98)),
        ] {
            XCTAssertEqual(keyboardFailure(frame: screen, settled: board, live: board, snapshot: other, target: subject), .keyMismatch)
            XCTAssertEqual(keyboardFailure(frame: screen, settled: board, live: board, snapshot: other,
                                           earlier: other, target: subject), .keyMismatch)
        }
        for (dy, reason) in [(-6, nil), (-7, .keyBottom), (3, .keyEnclosure)] as [(CGFloat, CaptureGuard?)] {
            let moved = inset.offsetBy(dx: 0, dy: dy)
            XCTAssertEqual(keyboardFailure(frame: landscape, settled: moved, live: moved, snapshot: moved, target: text), reason)
        }
        let excess = CGRect(x: 0, y: 610, width: 402, height: 177)
        XCTAssertEqual(keyboardFailure(frame: phone, settled: excess, live: excess, snapshot: excess,
                                       target: CGRect(x: 16, y: 200, width: 370, height: 98)), .keyBottom)
        assertKeyboardArea(landscape: KeyboardArea(app: landscape, keys: inset), portrait: KeyboardArea(app: phone, keys: upright))
        // The orientation mark touches the screen edge, where rounding can put it outside.
        let mark = CGRect(x: -1e-5, y: -1e-5, width: 4, height: 4)
        XCTAssertFalse(phone.encloses(mark))
        XCTAssertTrue(phone.encloses(mark.aligned))
        XCTAssertFalse(phone.encloses(mark.offsetBy(dx: -third, dy: 0).aligned))
        XCTAssertEqual(keyboardFailure(frame: landscape, settled: inset, live: inset, snapshot: .zero, target: text), .keyMismatch)
        let edges = CGRect(x: 16, y: 300 + third, width: 370, height: 48 + third)
        let coarse = CGRect(x: 16.00001, y: 300.33334, width: 369.99998, height: 48.33332)
        XCTAssertFalse(edges.matches(coarse))
        XCTAssertTrue(edges.matches(coarse.aligned) && edges.matches(edges.aligned))
        XCTAssertFalse(edges.matches(edges.offsetBy(dx: 0, dy: third).aligned))
        XCTAssertFalse(edges.matches(edges.offsetBy(dx: 0, dy: 0.02).aligned))
        XCTAssertEqual(CGRect.null.aligned, .null)
        XCTAssertEqual(keyboardFailure(frame: landscape, settled: inset.offsetBy(dx: third, dy: 0),
                                       live: inset, snapshot: inset, target: text), .keyChanged)
        XCTAssertEqual(keyboardFailure(frame: landscape, settled: inset, live: inset, snapshot: inset,
                                       target: text.offsetBy(dx: 0, dy: 49 + third)), .keyOverlap)
        XCTAssertEqual(inset.offsetBy(dx: 0, dy: 3).dockingFailure(in: landscape), .keyEnclosure)
        XCTAssertEqual(inset.offsetBy(dx: 0, dy: -7).dockingFailure(in: landscape), .keyBottom)
        XCTAssertEqual(inset.offsetBy(dx: 2, dy: 0).dockingFailure(in: landscape), .keySymmetry)
        XCTAssertEqual(inset.insetBy(dx: 35, dy: 0).dockingFailure(in: landscape), .keyWidth)
        XCTAssertEqual(CGRect(x: 75, y: 300, width: 724, height: 100).dockingFailure(in: landscape), .keyHeight)
        XCTAssertTrue(layout.viewport.matches(CGRect(x: 0, y: 78, width: 874, height: 160)))
        XCTAssertTrue(layout.viewport.encloses(text))
        XCTAssertFalse(text.targetSized)
        XCTAssertFalse(layout.viewport.encloses(text.offsetBy(dx: 0, dy: 49 + third)))
        let send = CGRect(x: 742, y: 194, width: 44, height: 44)
        XCTAssertTrue(send.targetSized && layout.viewport.encloses(send))
        XCTAssertFalse(layout.viewport.encloses(send.offsetBy(dx: 0, dy: third)))
        let modeled = CGRect(x: 78, y: 204, width: 718, height: 52)
        let visible = layout.viewport
        func next(_ rect: CGRect?, _ hits: Bool = true, _ swipes: Int = 0) -> RevealStep {
            RevealStep.next(frame: rect, viewport: visible, hittable: hits, swipes: swipes)
        }
        XCTAssertEqual(next(send, true, 4), .ready)
        XCTAssertEqual(next(send, false), .waitForHit)
        XCTAssertEqual(next(modeled), .up)
        XCTAssertEqual(next(modeled, false, 4), .exhausted)
        XCTAssertEqual(RevealStep.next(frame: modeled, viewport: visible, hittable: true, swipes: 1,
                                       previous: (modeled, visible)), .stalled)
        XCTAssertEqual(RevealStep.next(frame: modeled, viewport: visible, hittable: true, swipes: 1,
                                       previous: (modeled, visible.insetBy(dx: 0, dy: 1))), .up)
        XCTAssertEqual(SendFailure.scope(0, absent: .container), .container)
        XCTAssertEqual(SendFailure.scope(0), .missing)
        XCTAssertNil(SendFailure.scope(1))
        XCTAssertEqual(SendFailure.scope(2), .ambiguous)
        XCTAssertNil(SendFailure.motion(first: modeled, current: modeled.offsetBy(dx: 0, dy: -20), expected: inset, keyboard: inset))
        XCTAssertEqual(SendFailure.motion(first: modeled, current: send, expected: inset, keyboard: inset), .identity)
        XCTAssertEqual(SendFailure.motion(first: send, current: send, expected: inset, keyboard: nil), .keyboard)
        XCTAssertEqual(SendFailure.motion(first: send, current: send, expected: inset,
                                          keyboard: inset.offsetBy(dx: 0, dy: third)), .keyboard)
        XCTAssertEqual(next(send.offsetBy(dx: 0, dy: third)), .up)
        XCTAssertEqual(next(send.offsetBy(dx: 0, dy: -116 - third)), .down)
        XCTAssertEqual(next(send.offsetBy(dx: 0, dy: 1e-9)), .ready)
        XCTAssertEqual(next(send.offsetBy(dx: 0, dy: 1e-6)), .up)
        XCTAssertEqual(next(send.offsetBy(dx: -743, dy: 0)), .horizontal)
        XCTAssertEqual(next(visible.insetBy(dx: 0, dy: -1)), .oversized)
        XCTAssertEqual(next(nil), .missing)
        XCTAssertEqual(next(.zero), .invalid)
        XCTAssertEqual(next(.infinite), .invalid)
        XCTAssertEqual(RevealStep.next(frame: send, viewport: .zero, hittable: true, swipes: 0), .invalid)
        XCTAssertEqual(RevealStep.next(frame: modeled, viewport: landscape, hittable: true, swipes: 1), .ready)
        XCTAssertTrue(DragTrack.padded(text).matches(CGRect(x: 78, y: 156, width: 718, height: 44)))
        XCTAssertEqual(Layout(app: landscape, page: landscape, field: text.offsetBy(dx: 0, dy: 1e-5), keys: inset,
                              tab: layout.tab, nav: layout.nav).field, text)
        let path = DragTrack.make(scroll: landscape, viewport: visible, window: landscape,
                                  editor: text, controls: [modeled])
        XCTAssertEqual(path?.x, 804)
        let shifted = inset.offsetBy(dx: third, dy: 0)
        XCTAssertEqual(path?.clearsKeyboard(shifted, in: landscape), true)
        XCTAssertEqual(keyboardFailure(frame: landscape, settled: inset, live: inset,
                                       snapshot: shifted, earlier: inset, target: text), .keyMismatch)
        XCTAssertEqual(path?.path.matches(CGRect(x: 801, y: 103.8, width: 6, height: 108.4)), true)
        XCTAssertEqual(path?.clearsKeyboard(.null, in: landscape), false)
        XCTAssertEqual(path?.clearsKeyboard(CGRect(x: 75, y: 210, width: 724, height: 190), in: landscape), false)
        let picker = CGRect(x: 62, y: 130, width: 750, height: 50)
        let gutter = DragTrack.make(scroll: landscape, viewport: visible, window: landscape,
                                    editor: text, controls: [picker, DragTrack.padded(DragTrack.padded(text)), modeled])
        XCTAssertEqual(gutter?.x, 820)
        XCTAssertEqual(gutter?.top ?? 0, 106.8, accuracy: 1e-8)
        XCTAssertEqual(gutter?.bottom ?? 0, 209.2, accuracy: 1e-8)
        XCTAssertEqual(DragTrack.make(scroll: landscape, viewport: visible, window: landscape,
                                      editor: text, controls: [picker.insetBy(dx: -20, dy: 0)])?.x, 846)
        XCTAssertEqual(DragTrack.make(scroll: landscape, viewport: visible, window: landscape,
                                      editor: text, controls: [CGRect(x: 62, y: 130, width: 812, height: 50)])?.x, 54)
        // The finger covers 3 pt on each side, and that has to fit inside the clip as well.
        for (width, x) in [(741, 847), (742, 70)] as [(CGFloat, CGFloat)] {
            let field = CGRect(x: 88, y: 167, width: width, height: 22)
            XCTAssertEqual(DragTrack.make(scroll: landscape, viewport: visible, window: landscape,
                                          editor: field, controls: [])?.x, x)
        }
        XCTAssertNil(DragTrack.make(scroll: landscape, viewport: visible, window: landscape,
                                    editor: text, controls: [CGRect(x: 1, y: 1, width: -1, height: 30)]))
        XCTAssertEqual((path?.bottom ?? 0) - (path?.top ?? 0), 102.4, accuracy: 1e-8)
        XCTAssertNil(DragTrack.make(scroll: visible.insetBy(dx: 84, dy: 0), viewport: visible,
                                    window: landscape, editor: text, controls: []))
        XCTAssertNil(DragTrack.make(scroll: landscape, viewport: visible,
                                    window: landscape, editor: text, controls: [visible]))
        let cropped = CGRect(x: 78, y: 204, width: 718, height: 34)
        let absent = CGRect(x: 78, y: 402, width: 718, height: 0)
        func discover(_ rect: CGRect, hits: Bool = true) -> RevealStep {
            RevealStep.next(frame: rect, viewport: visible, hittable: hits, swipes: 0, sending: true)
        }
        XCTAssertEqual(discover(cropped), .up)
        XCTAssertEqual(discover(absent, hits: false), .up)
        XCTAssertEqual(discover(cropped.offsetBy(dx: 0, dy: -10)), .tooSmall)
        XCTAssertEqual(discover(cropped.offsetBy(dx: 0, dy: -126)), .down)
        XCTAssertEqual(discover(send), .ready)
        XCTAssertEqual(discover(send, hits: false), .waitForHit)
        XCTAssertEqual(discover(.null), .invalid)
        XCTAssertEqual(discover(.infinite), .invalid)
        XCTAssertEqual(discover(CGRect(x: 78, y: 402, width: 718, height: -1)), .invalid)
        let moving = CGRect(x: 78, y: 175, width: 718, height: 46)
        let exposed = modeled.offsetBy(dx: 0, dy: -29 - third)
        XCTAssertNil(SendFailure.motion(first: moving, current: exposed, expected: inset, keyboard: inset))
        XCTAssertFalse(moving.sameBounds(exposed))
        XCTAssertFalse(exposed.sameBounds(exposed.offsetBy(dx: 0, dy: third)))
        XCTAssertTrue(exposed.sameBounds(exposed.offsetBy(dx: 0, dy: 1e-9)))
        XCTAssertEqual(discover(exposed), .ready)

        let start = ContinuousClock.now
        let deadline = start.advanced(by: .seconds(2))
        var poll = SendPoll()
        func tick(_ ms: Int, _ step: RevealStep, _ rect: CGRect? = nil, swipes: Int = 1) -> SendPoll.Decision {
            let current = Layout(app: landscape, page: landscape, field: rect ?? exposed, keys: inset,
                                 tab: layout.tab, nav: layout.nav)
            return poll.observe(current, step: step, swipes: swipes,
                                now: start.advanced(by: .milliseconds(ms)), deadline: deadline)
        }
        XCTAssertEqual(tick(75, .waitForHit), .waiting)
        XCTAssertEqual(tick(2_075, .waitForHit), .refuse(.notHittable))
        XCTAssertEqual(tick(2_000, .waitForHit), .refuse(.notHittable))
        XCTAssertEqual(tick(2_000, .ready), .refuse(.readDeadline))
        XCTAssertEqual(tick(2_001, .up, cropped, swipes: 0), .refuse(.readDeadline))
        XCTAssertEqual(tick(100, .up, cropped, swipes: 0), .decide)
        XCTAssertEqual(tick(100, .ready, moving), .waiting)
        XCTAssertEqual(tick(325, .ready), .waiting)
        XCTAssertEqual(tick(400, .waitForHit), .waiting)
        XCTAssertEqual(tick(550, .ready), .waiting)
        XCTAssertEqual(tick(774, .ready), .waiting)
        XCTAssertEqual(tick(775, .ready), .decide)
        let refresh = CGRect(x: 0, y: -100, width: 874, height: 44)
        XCTAssertEqual(DragTrack.make(scroll: landscape, viewport: visible, window: landscape,
                                      editor: text, controls: [refresh, .zero, cropped])?.x, 804)
        XCTAssertNil(DragTrack.make(scroll: landscape, viewport: visible, window: landscape,
                                    editor: text, controls: [.null]))
        let bars = phone.visible(in: phone, nav: CGRect(x: 0, y: 0, width: 402, height: 98),
                                 tab: CGRect(x: 0, y: 791, width: 402, height: 83), keys: nil)
        let upper = CGRect(x: 16, y: 40, width: 370, height: 44)
        let lower = CGRect(x: 16, y: 800, width: 370, height: 48)
        XCTAssertEqual(RevealStep.next(frame: upper, viewport: bars, hittable: true, swipes: 0), .down)
        XCTAssertEqual(RevealStep.next(frame: lower, viewport: bars, hittable: true, swipes: 0), .up)
        XCTAssertEqual(RevealStep.next(frame: lower, viewport: phone, hittable: true, swipes: 0), .ready)
        XCTAssertEqual(RevealStep.next(frame: lower.offsetBy(dx: 0, dy: -180), viewport: bars,
                                       hittable: false, swipes: 1, fallback: true), .up)
        XCTAssertEqual(RevealStep.next(frame: nil, viewport: .zero, hittable: false, swipes: 0), .invalid)
        let narrow = CGRect(x: 0, y: 0, width: 320, height: 640)
        let narrowClip = CGRect(x: 0, y: 60, width: 320, height: 380)
        let fullRow = CGRect(x: 8, y: 290, width: 304, height: 44)
        let fallback = DragTrack.make(scroll: narrow, viewport: narrowClip, window: narrow,
                                      editor: nil, controls: [fullRow])
        XCTAssertTrue((fallback?.bottom ?? .infinity) < fullRow.minY)
        XCTAssertGreaterThanOrEqual(fallback?.x ?? 0, 24)
        XCTAssertLessThanOrEqual(fallback?.x ?? .infinity, narrow.width - 24)
        let wide = CGRect(x: 0, y: 0, width: 800, height: 400)
        let limit = CGRect(x: 101, y: 272, width: 600, height: 120)
        XCTAssertTrue(limit.docked(in: wide))
        XCTAssertFalse(limit.offsetBy(dx: third, dy: 0).docked(in: wide))
        XCTAssertFalse(limit.offsetBy(dx: 0, dy: -third).docked(in: wide))
        XCTAssertFalse(limit.insetBy(dx: third, dy: 0).docked(in: wide))
        XCTAssertFalse(limit.insetBy(dx: 0, dy: third).docked(in: wide))
        XCTAssertTrue(CGRect(x: 0, y: 140, width: 800, height: 260).docked(in: wide))
        XCTAssertFalse(CGRect(x: 0, y: 139, width: 800, height: 261).docked(in: wide))
        let tall = CGRect(x: 0, y: 0, width: 400, height: 800)
        let portrait = CGRect(x: 20, y: 640, width: 360, height: 160)
        XCTAssertTrue(portrait.docked(in: tall))
        XCTAssertFalse(portrait.insetBy(dx: third, dy: 0).docked(in: tall))
        XCTAssertFalse(portrait.insetBy(dx: 0, dy: third).docked(in: tall))
        XCTAssertTrue(portrait.offsetBy(dx: 0, dy: -75).docked(in: tall))
        XCTAssertEqual(portrait.offsetBy(dx: 0, dy: -75 - third).dockingFailure(in: tall), .keyBottom)
        XCTAssertEqual(portrait.offsetBy(dx: 0, dy: -80 - third).dockingFailure(in: tall), .keyBottom)
        XCTAssertFalse(inset.docked(in: .null))
        for refused in [CGRect.zero, .infinite, .null, CGRect(x: CGFloat.nan, y: 0, width: 800, height: 120),
                        CGRect(x: 0, y: 280, width: CGFloat.infinity, height: 120),
                        CGRect(x: 0, y: 400, width: 800, height: -120),
                        CGRect(x: 200, y: 120, width: 400, height: 180),
                        CGRect(x: 0, y: 399, width: 800, height: 1),
                        CGRect(x: -1, y: 280, width: 800, height: 120),
                        limit.offsetBy(dx: 0, dy: 9)] {
            XCTAssertFalse(refused.docked(in: wide))
        }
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
        var accepted: Layout?
        var diagnostic: Layout?
        let ready = stable {
            accepted = nil
            guard app.state == .runningForeground, self.traits(app, "dark-large-compact").exists,
                  app.tabBars.count == 1, app.navigationBars.count == 1, app.keyboards.count == 1,
                  app.scrollViews.matching(identifier: "pm-page").count == 1 else { return nil }
            // Any of these may leave between its count and its read. The wait then reads all of them again.
            guard let page = self.seen(scroll, as: .scrollView), let row = try? field.snapshot(),
                  let keys = self.seen(app.keyboards.element, as: .keyboard),
                  let nav = self.seen(app.navigationBars.element, as: .navigationBar),
                  let bar = try? app.tabBars.element.snapshot(), bar.elementType == .tabBar,
                  holds(bar, { $0.elementType == .button && $0.label == "Private PM" && $0.isSelected }) else { return nil }
            let sample = Layout(app: app.frame.aligned, page: page, field: row.frame.aligned, keys: keys,
                                tab: bar.frame.aligned, nav: nav, left: XCUIDevice.shared.orientation == .landscapeLeft)
            if sample.measurable { diagnostic = sample }
            guard field.isHittable, row.value as? String == "Test" else { return nil }
            guard sample.consistent, sample.viewport.encloses(sample.field) else { return nil }
            accepted = sample
            return [sample.app, sample.page, sample.field, sample.keys, sample.nav, sample.tab]
        }
        diagnostic?.report(step)
        return ready ? accepted : nil
    }

    @MainActor private func waitForWarning(_ error: XCUIElement, in app: XCUIApplication, attempt: Int) {
        XCTAssertTrue(stable(timeout: 5) {
            guard app.state == .runningForeground, let row = try? error.snapshot(), error.isHittable,
                  row.value as? String == "attempt-\(attempt)", row.label.contains("trusted HTTPS"),
                  app.keyboards.count == 1, app.navigationBars.count == 1,
                  app.scrollViews.matching(identifier: "page").count == 1,
                  let keyboard = self.seen(app.keyboards.element, as: .keyboard),
                  let nav = self.seen(app.navigationBars.element, as: .navigationBar),
                  let page = self.seen(app.scrollViews.matching(identifier: "page").element, as: .scrollView)
            else { return nil }
            let frame = row.frame.aligned
            let window = app.frame.aligned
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
        guard until({ fields.count == 1 && buttons.count == 1 }) else {
            let reason: SendFailure = fields.count > 1 || buttons.count > 1 ? .ambiguous : .missing
            SendProbe.emit(reason, swipes: 0, flags: [buttons.count > 0, false, false, app.keyboards.count == 1],
                           first: nil, end: nil)
            return XCTFail("Expected one composer and action")
        }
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
        let send = buttons.firstMatch
        let probe = SendProbe(layout)
        guard reveal(send, in: app, scoped: scroll, probe: probe) else { return }
        guard let action = probe.accepted, probe.hittable, probe.enabled else {
            probe.report(.unsettled)
            return XCTFail("Send must settle above the open keyboard")
        }
        if let reason = probe.read(app, scroll, send) {
            probe.report(reason)
            return failOnce("Expected the same composer and action", file: #filePath, line: #line)
        }
        guard let last = probe.last, last.matches(action), last.viewport.matches(action.viewport),
              action.field.targetSized, action.consistent, action.viewport.targetSized, action.viewport.encloses(action.field),
              action.field.maxY <= action.keys.minY + 1e-8, probe.hittable, probe.enabled, probe.keyboard,
              last.field.targetSized, last.consistent, last.viewport.encloses(last.field),
              last.field.maxY <= last.keys.minY + 1e-8 else {
            probe.report(.layout)
            return XCTFail("Send must remain available without submitting or dismissing")
        }
        action.report(2)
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
