import Foundation
#if canImport(CryptoKit)
import CryptoKit
#elseif os(Linux)
import COpenSSL
#endif

extension Data {
    var fingerprint: String {
        #if canImport(CryptoKit)
        let bytes = SHA256.hash(data: self)
        #elseif os(Linux)
        var bytes = [UInt8](repeating: 0, count: Int(SHA256_DIGEST_LENGTH))
        _ = withUnsafeBytes { SHA256($0.bindMemory(to: UInt8.self).baseAddress, count, &bytes) }
        #endif
        return "sha256:" + bytes.map { String(format: "%02x", $0) }.joined()
    }
}

struct ProposalCapabilities: Decodable {
    let version, nativeDetail, model, effort: String
    let manualAvailable, nativeAvailable, canInvite: Bool

    var phoneProfile: Bool {
        version == "proposal/1" && !canInvite && !nativeAvailable && model == "gpt-6.3-astra" && effort == "xhigh"
    }
}

struct PythonBuffer {
    private(set) var text = ""
    private(set) var fromFile = false
    private(set) var rejectedImport = false

    mutating func accept(_ bytes: Data) throws {
        guard let literal = String(data: bytes, encoding: .utf8),
              literal.utf8.elementsEqual(bytes), ManualInput.validText(literal) else {
            importFailed(cancelled: false)
            throw Failure.input
        }
        text = literal
        fromFile = true
        rejectedImport = false
    }

    mutating func importFailed(cancelled: Bool) {
        if !cancelled {
            self = Self()
            rejectedImport = true
        }
    }

    mutating func edit(_ value: String) {
        text = value
        fromFile = false
        if ManualInput.validText(value) { rejectedImport = false }
    }

    var summary: String { (fromFile ? "Imported unchanged" : "Edited or pasted") + " · " + Self.describe(text) }

    static func describe(_ text: String) -> String {
        var cr = 0, lf = 0, pairs = 0
        var previous: UInt8?
        for byte in text.utf8 {
            if byte == 13 { cr += 1 }
            if byte == 10 {
                if previous == 13 { pairs += 1; cr -= 1 } else { lf += 1 }
            }
            previous = byte
        }
        let tail = text.utf8.suffix(2)
        let end = tail.elementsEqual([13, 10]) ? "ends in CRLF" : previous == 10 ? "ends in LF"
            : previous == 13 ? "ends in CR" : "no final newline"
        return "\(text.utf8.count) bytes · \(pairs) CRLF, \(lf) LF, \(cr) CR · \(end)"
    }
}

struct ManualInput: Encodable {
    let intakeId: String
    let intakeRevision: Int
    let roomId: String
    let spans: [Span]
    let mode = "manual"
    let source, manualCandidate: String
    let requiredIdentifiers: [String]
    let participantDeviceIds: [String] = []

    static let keywords: Set<String> = [
        "False", "None", "True", "and", "as", "assert", "async", "await", "break", "class", "continue",
        "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in",
        "is", "lambda", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield"
    ]

    static func validNames(_ names: [String]) -> Bool {
        names.count <= 8 && Set(names).count == names.count && names.allSatisfy { name in
            !keywords.contains(name) && name.range(of: #"^[A-Za-z_][A-Za-z_0-9]{0,63}\z"#, options: .regularExpression) != nil
        }
    }

    static func validText(_ text: String, limit: Int = 32_768) -> Bool {
        text.utf8.count <= limit && text.hasText && text.unicodeScalars.allSatisfy { c in
            if [9, 10, 13, 32].contains(c.value) { return true }
            switch c.properties.generalCategory {
            case .control, .format, .privateUse, .unassigned, .surrogate, .lineSeparator, .paragraphSeparator:
                return false
            default: return true
            }
        }
    }

    var released: String { spans.map(\.quote).joined(separator: "\n") }

    func validate(against intake: Intake, room: Room) throws {
        guard intake.id == intakeId, intake.revision == intakeRevision, room.id == roomId, room.project,
              try intake.selection(Set(spans.map(\.id))).elementsEqual(spans, by: { original, sent in
                  original.startUtf8 == sent.startUtf8 && original.endUtf8Exclusive == sent.endUtf8Exclusive
                      && original.quote.utf8.elementsEqual(sent.quote.utf8)
              }),
              Self.validText(released, limit: 4096), Self.validText(source), Self.validText(manualCandidate),
              !source.utf8.elementsEqual(manualCandidate.utf8), Self.validNames(requiredIdentifiers)
        else { throw Failure.input }
    }
}

struct ProposalManifest: Codable {
    struct Participant: Codable, Identifiable {
        let deviceId, name: String
        var id: String { deviceId }
    }

    let version, roomId, roomName: String
    let audienceEpoch: Int
    let participants: [Participant]
    let mode, filename, source, sourceDigest: String
    let manualCandidate: String?
    let releasedText: String
    let requiredIdentifiers, pmAdditions: [String]
    let provider: String
    let model, effort: String?
    let payer: String
    let permissions, checks, limitations: [String]

    static let requiredChecks: Set<String> = ["source_syntax", "candidate_syntax", "identifiers"]
    static func validCheckNames(_ names: [String]) -> Bool {
        names.count <= 16 && Set(names.map(\.comparisonKey)).count == names.count && names.allSatisfy {
            $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)
                && $0.unicodeScalars.count <= 16_384 && ManualInput.validText($0, limit: 65_536)
                && !$0.unicodeScalars.contains { [9, 10, 13].contains($0.value) }
        }
    }

    func validate(room: Room, deviceId: String) throws {
        guard version == "proposal/1", filename == "source.py", roomId == room.id, room.project,
              room.name.utf8.elementsEqual(roomName.utf8), room.audienceEpoch == audienceEpoch,
              participants.contains(where: { $0.id == deviceId }),
              Set(participants.map(\.id)).count == participants.count,
              ManualInput.validText(source), Data(source.utf8).fingerprint == sourceDigest,
              ManualInput.validText(releasedText, limit: 4096), ManualInput.validNames(requiredIdentifiers),
              Self.requiredChecks.isSubset(of: checks), Self.validCheckNames(checks),
              !pmAdditions.isEmpty, !limitations.isEmpty, !permissions.isEmpty, payer.hasText
        else { throw Failure.unsafePreview }
        switch mode {
        case "manual":
            guard let manualCandidate, ManualInput.validText(manualCandidate),
                  !source.utf8.elementsEqual(manualCandidate.utf8), provider == "None", model == nil,
                  effort == nil, payer == "No provider" else { throw Failure.unsafePreview }
        case "codex":
            guard manualCandidate == nil, provider == "OpenAI Codex", model == "gpt-6.3-astra",
                  effort == "xhigh", payer != "No provider" else { throw Failure.unsafePreview }
        default: throw Failure.unsafePreview
        }
    }

    // proposal/1 has fixed ASCII field names and requires explicit nulls.
    func digest() throws -> String {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard var body = try JSONSerialization.jsonObject(with: encoder.encode(self)) as? [String: Any] else {
            throw Failure.incompatible
        }
        for key in ["manual_candidate", "model", "effort"] where body[key] == nil { body[key] = NSNull() }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes]).fingerprint
    }
}

struct ProposalPreview: Decodable {
    let grantId, nonce, manifestDigest, expiresAt: String
    let manifest: ProposalManifest

    func validate(input: ManualInput, room: Room, deviceId: String, now: Date = Date()) throws {
        guard let expiry = expiresAt.instant, expiry > now else { throw Failure.expired }
        try manifest.validate(room: room, deviceId: deviceId)
        guard manifest.mode == "manual", manifest.participants.count == 1,
              manifest.source.utf8.elementsEqual(input.source.utf8),
              let candidate = manifest.manualCandidate, candidate.utf8.elementsEqual(input.manualCandidate.utf8),
              manifest.requiredIdentifiers == input.requiredIdentifiers,
              manifest.releasedText.utf8.elementsEqual(input.released.utf8),
              try manifest.digest() == manifestDigest, !grantId.isEmpty, !nonce.isEmpty
        else { throw Failure.unsafePreview }
    }
}

struct ProposalList: Decodable { let proposals: [Proposal] }
struct ProposalDecision: Decodable { let proposal: Proposal? }

struct Proposal: Decodable, Identifiable {
    // Local read identity. A removed proposal must be inspected again even if it returns at the same revision.
    private(set) var observation = UUID()
    private enum CodingKeys: String, CodingKey {
        case proposalId, roomId, mode, state, stopState, status, providerState, billingState, createdAt, updatedAt
        case revision, canStop, timeline, receiptId
    }
    let proposalId, roomId, mode, state, stopState, status, providerState, billingState, createdAt, updatedAt: String
    let revision: Int
    let canStop: Bool
    let timeline: [Objective.Event]
    let receiptId: String?
    var id: String { proposalId }
    mutating func continueObservation(from other: Proposal?) {
        guard let other, id == other.id, roomId == other.roomId, mode == other.mode, createdAt == other.createdAt,
              revision == other.revision, state == other.state, stopState == other.stopState, canStop == other.canStop,
              receiptId == other.receiptId, providerState == other.providerState, billingState == other.billingState
        else { return }
        observation = other.observation
    }
    var path: String { "/proposal/v1/proposals/\(id)" }
    var known: Bool {
        ["manual", "codex"].contains(mode) && revision > 0 &&
        ["ready", "running", "checking", "checked", "failed", "held"].contains(state) &&
        ["active", "stopping", "stopped", "unconfirmed"].contains(stopState) &&
        ["not_started", "completed", "cancelled", "unknown"].contains(providerState) &&
        ["not_applicable", "settled", "unknown"].contains(billingState) &&
        (mode != "manual" || (providerState == "not_started" && billingState == "not_applicable"))
    }
    var stoppable: Bool { known && canStop && stopState == "active" && ["ready", "running", "checking"].contains(state) }
    var uncertain: Bool { stopState == "unconfirmed" || providerState == "unknown" || billingState == "unknown" }
    var label: String {
        guard known else { return "Unavailable. Check the service version." }
        switch stopState {
        case "unconfirmed": return "Local Stop unconfirmed"
        case "stopping": return "Stop accepted. Waiting for local closure."
        case "stopped": return "Local work stopped"
        default: return state == "checked" ? "Structure checked. Behavior untested." : state.capitalized
        }
    }
}

struct ProposalReceipt: Decodable {
    struct Check: Decodable { let name, result, evidence: String }
    let receiptId, proposalId, mode, state, summary, manifestDigest, sourceDigest, candidateDigest: String
    let candidate: String?
    let diff, diffDigest: String
    let checks: [Check]
    let limitations: [String]
    let providerState, billingState: String
    let applied: Bool

    func hasAllObservations(for manifest: ProposalManifest) -> Bool {
        Set(manifest.checks).union(ProposalManifest.requiredChecks).isSubset(of: checks.map(\.name))
    }

    func validate(for item: Proposal, manifest: ProposalManifest) throws {
        guard item.known, !applied, item.receiptId == receiptId, item.id == proposalId,
              item.roomId == manifest.roomId, item.mode == mode, mode == manifest.mode,
              state == item.state, ["checked", "failed"].contains(state),
              providerState == item.providerState, billingState == item.billingState,
              try manifest.digest() == manifestDigest, sourceDigest == manifest.sourceDigest,
              Data(diff.utf8).fingerprint == diffDigest, !limitations.isEmpty,
              ProposalManifest.validCheckNames(checks.map(\.name)),
              checks.allSatisfy({ $0.name.hasText && ["pass", "fail", "inconclusive"].contains($0.result) && $0.evidence.hasText })
        else { throw Failure.proof }
        if let candidate {
            guard ManualInput.validText(candidate), Data(candidate.utf8).fingerprint == candidateDigest,
                  mode != "manual" || manifest.manualCandidate?.utf8.elementsEqual(candidate.utf8) == true
            else { throw Failure.proof }
        } else if !candidateDigest.isEmpty || !diff.isEmpty || state == "checked" { throw Failure.proof }
        if state == "checked" {
            guard let candidate, !candidate.utf8.elementsEqual(manifest.source.utf8), diff.hasText,
                  item.stopState == "active", !item.canStop, mode != "codex" || providerState == "completed",
                  hasAllObservations(for: manifest),
                  checks.allSatisfy({ $0.result == "pass" }) else { throw Failure.proof }
        } else if !checks.isEmpty {
            guard checks.contains(where: { $0.result != "pass" }) else { throw Failure.proof }
        }
    }
}

struct ProposalDetail {
    let observation: UUID
    let manifest: ProposalManifest
    let receipt: ProposalReceipt?
    let approvedHere: Bool
}
