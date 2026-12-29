import Foundation

struct Room: Codable, Identifiable, Equatable {
    let roomId, name, visibility, template: String
    let audienceEpoch: Int
    let bots: [Bot]
    var id: String { roomId }
    var project: Bool { visibility == "solo" && template == "starter" }
    var personal: Bool { visibility == "personal" && template == "personal" }
    var readers: String { (["Owner", "PM"] + bots.map(\.name)).joined(separator: ", ") }
    var clearAudience: Bool {
        guard project, bots.count == 2, let coder = specialist("Coder"), let checker = specialist("Checker"),
              coder.id.hasText, checker.id.hasText, coder.id != checker.id else { return false }
        return NewRoom(name: name, coderName: coder.name, checkerName: checker.name).distinctSpecialists
    }
    static let audienceWarning = "This room has ambiguous specialist names. Choose a different room or create one with distinct names before sharing."

    func specialist(_ actor: String) -> Bot? {
        guard ["Coder", "Checker"].contains(actor) else { return nil }
        let matches = bots.filter { $0.role == actor.lowercased() }
        return matches.count == 1 ? matches.first : nil
    }

    func activity(objectives: [Objective], proposals: [Proposal]) -> String {
        let latest = objectives.filter { $0.roomId == id }.max { $0.updatedAt < $1.updatedAt }
        if let proposal = proposals.filter({ $0.roomId == id }).max(by: { $0.updatedAt < $1.updatedAt }),
           latest == nil || proposal.updatedAt >= (latest?.updatedAt ?? "") {
            return proposal.label
        }
        return latest?.label ?? "No work yet"
    }
}

struct Bot: Codable, Identifiable, Equatable {
    let botId, name, role: String
    var id: String { botId }
}

struct Note: Codable, Identifiable {
    let noteId, text, createdAt: String
    var id: String { noteId }
}

struct Item: Codable, Identifiable {
    let itemId, text, createdAt: String
    let done: Bool
    let revision: Int
    var id: String { itemId }
}

struct Inbox: Codable {
    let version, cursor, deviceId, provider, runnerDetail: String
    let admin, runnerAvailable: Bool
    let rooms: [Room]
    let intakes: [Intake]
    let items: [Item]
    let objectives: [Objective]

    func validate(device: Device) throws {
        guard version == "local/1", deviceId == device.deviceId, admin == device.admin,
              !admin, !cursor.isEmpty,
              Set(rooms.map(\.id)).count == rooms.count,
              Set(objectives.map(\.id)).count == objectives.count,
              Set(intakes.map(\.id)).count == intakes.count,
              Set(items.map(\.id)).count == items.count,
              objectives.allSatisfy({ goal in rooms.contains { $0.project && $0.id == goal.roomId } })
        else { throw Failure.incompatible }
    }

    var localOnly: Bool {
        provider == "None · local only" && (runnerDetail == "Local deterministic runner"
            || (!runnerAvailable && runnerDetail == "Local runner unavailable"))
    }
}

struct Conversation: Codable {
    let cursor: String
    let room: Room
    let notes: [Note]
    let objectives: [Objective]

    func validate(for expected: Room) throws {
        guard room == expected, !cursor.isEmpty,
              objectives.allSatisfy({ $0.roomId == expected.id && expected.project }),
              Set(notes.map(\.id)).count == notes.count,
              Set(objectives.map(\.id)).count == objectives.count else { throw Failure.incompatible }
    }
}

struct Span: Codable, Equatable, Identifiable {
    let startUtf8, endUtf8Exclusive: Int
    let quote: String
    var id: Int { startUtf8 }
}

struct Intake: Codable, Identifiable {
    let intakeId, text, intent, createdAt, route: String
    let revision: Int
    let candidateRoomIds: [String]
    let spans: [Span]
    let objectiveId, roomId: String?
    var id: String { intakeId }

    var open: Bool {
        intent == "request" && ["ambiguous", "suggested", "unmatched", "private"].contains(route)
            && objectiveId == nil && roomId == nil
    }

    func selection(_ starts: Set<Int>) throws -> [Span] {
        let bytes = Array(text.utf8)
        var end = 0
        for span in spans {
            guard span.startUtf8 >= end, span.endUtf8Exclusive > span.startUtf8,
                  span.endUtf8Exclusive <= bytes.count,
                  span.quote.utf8.elementsEqual(bytes[span.startUtf8..<span.endUtf8Exclusive])
            else { throw Failure.unsafePreview }
            end = span.endUtf8Exclusive
        }
        let result = spans.filter { starts.contains($0.id) }
        guard open, (1...32).contains(starts.count), result.count == starts.count else { throw Failure.unsafePreview }
        return result
    }
}

struct Preview: Codable {
    let grantId, nonce, manifestDigest, expiresAt: String
    let manifest: Manifest

    struct Manifest: Codable {
        let roomId, roomName, provider, runner, template, releasedText: String
        let audienceEpoch, policyRevision: Int
        let audience, pmAdditions: [String]
    }

    func validate(room: Room, spans: [Span], now: Date = Date()) throws {
        let m = manifest
        let readers = ["Owner", "PM"] + room.bots.map(\.name)
        guard room.project, m.roomId == room.id, m.roomName.utf8.elementsEqual(room.name.utf8),
              m.audienceEpoch == room.audienceEpoch, m.template == room.template,
              room.clearAudience,
              m.audience.elementsEqual(readers, by: { $0.utf8.elementsEqual($1.utf8) }),
              m.policyRevision > 0, !m.pmAdditions.isEmpty,
              m.runner == "Local deterministic runner", m.provider == "None · local only",
              !grantId.isEmpty, !nonce.isEmpty, manifestDigest.isDigest, !spans.isEmpty
        else { throw Failure.unsafePreview }
        // Only a separator between intact source spans may be introduced.
        var bytes = m.releasedText.utf8[...]
        for (index, span) in spans.enumerated() {
            if index > 0 {
                while let first = bytes.first, [10, 13, 32, 9].contains(first), !bytes.starts(with: span.quote.utf8) {
                    bytes.removeFirst()
                }
            }
            guard bytes.starts(with: span.quote.utf8) else { throw Failure.unsafePreview }
            bytes = bytes.dropFirst(span.quote.utf8.count)
        }
        guard bytes.isEmpty else { throw Failure.unsafePreview }
        guard let expiry = expiresAt.instant, expiry > now else { throw Failure.expired }
    }
}

struct Objective: Codable, Identifiable {
    let objectiveId, roomId: String
    let revision, attempt: Int
    let state, stopState, releasedText, status, createdAt, updatedAt: String
    let pmAdditions: [String]
    let canStop, canRetry: Bool
    let receiptId: String?
    let timeline: [Event]
    var id: String { objectiveId }

    struct Event: Codable {
        let actor, text, createdAt: String
    }

    var known: Bool {
        ["ready", "running", "verifying", "verified", "partial", "failed", "held"].contains(state)
            && ["active", "stopping", "stopped", "unconfirmed"].contains(stopState)
    }

    var stoppable: Bool { known && canStop && stopState == "active" }
    var retryable: Bool {
        known && canRetry && !canStop && (stopState == "stopped" || (stopState == "active" && state == "failed"))
    }
    var waiting: Bool { stopState == "stopping" || (stopState == "active" && ["ready", "running", "verifying"].contains(state)) }
    var needsAttention: Bool { !known || stopState == "unconfirmed" || (stopState == "active" && ["failed", "partial", "held"].contains(state)) }
    var label: String {
        guard known else { return "Status unavailable" }
        switch stopState {
        case "unconfirmed": return "Stop unconfirmed. Work may continue."
        case "stopping": return "Stop accepted. Waiting for confirmation."
        case "stopped": return "Stopped"
        default: return state == "verified" ? "Check proof" : state.capitalized
        }
    }
}

struct Receipt: Codable {
    let receiptId, objectiveId, state, summary, baseDigest, candidateDigest, diff: String
    let attempt: Int
    let applied: Bool
    let limitations: [String]
    let checks: [Check]

    struct Check: Codable {
        let name, baseline, result, evidence, candidateDigest: String
        let collected, passed: Int
    }

    func validate(for goal: Objective) throws {
        guard goal.known, goal.id == objectiveId, goal.receiptId == receiptId, goal.attempt == attempt,
              state == goal.state, !applied, ["verified","partial","failed","held"].contains(state),
              checks.allSatisfy({ check in
                  check.candidateDigest == candidateDigest && check.collected >= check.passed && check.passed >= 0
                      && ["pass","fail","inconclusive","skipped"].contains(check.result)
                      && ["pass","fail","not_applicable","inconclusive"].contains(check.baseline)
              }) else { throw Failure.proof }
        if !diff.isEmpty || state == "verified" || !checks.isEmpty {
            guard candidateDigest.isDigest, baseDigest.isDigest, baseDigest != candidateDigest, diff.hasText
            else { throw Failure.proof }
        }
        if state == "verified" {
            guard checks.contains(where: { $0.baseline == "fail" }),
                  checks.allSatisfy({ $0.result == "pass" && $0.passed > 0 && $0.collected == $0.passed && $0.evidence.hasText })
            else { throw Failure.proof }
        }
    }
}

extension String {
    var isDigest: Bool { utf8.count == 71 && range(of: "^sha256:[0-9a-f]{64}$", options: .regularExpression) != nil }
    var instant: Date? { ISO8601DateFormatter().date(from: self) }
    var hasText: Bool { !trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var sendableText: Bool { hasText && unicodeScalars.count <= 16384 }
}
