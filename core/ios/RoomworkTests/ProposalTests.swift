import Foundation
import XCTest
@testable import Roomwork

final class ProposalTests: XCTestCase {
    private let room = Room(roomId: "room_web", name: "Atlas Web", visibility: "solo",
                            template: "starter", audienceEpoch: 1, bots: [])
    private let source = "def total(n):\r\n    # café / 税\r\n    return n\r\n"
    private let changed = "def total(n):\r\n    # café / 税\r\n    return n + 1"
    private let request = "Increment total.\nNo push."
    private let diff = "-    return n\r\n+    return n + 1\n"

    private func manifest(native: Bool = false, extraChecks: [String] = []) -> ProposalManifest {
        ProposalManifest(version: "proposal/1", roomId: room.id, roomName: room.name, audienceEpoch: 1,
                         participants: [.init(deviceId: "dev_abc", name: "Synthetic phone")],
                         mode: native ? "codex" : "manual", filename: "source.py", source: source,
                         sourceDigest: Data(source.utf8).fingerprint, manualCandidate: native ? nil : changed,
                         releasedText: request, requiredIdentifiers: ["total"], pmAdditions: ["Check structure."],
                         provider: native ? "OpenAI Codex" : "None", model: native ? "gpt-6.3-astra" : nil,
                         effort: native ? "xhigh" : nil, payer: native ? "Owner subscription" : "No provider",
                         permissions: ["Inspect text"], checks: ["source_syntax", "candidate_syntax", "identifiers"] + extraChecks,
                         limitations: ["Behavior untested."])
    }

    private func preview(_ packet: ProposalManifest, expires: String = "2099-01-01T00:00:00Z") throws -> ProposalPreview {
        try ProposalPreview(grantId: "gr_manual", nonce: UUID().uuidString, manifestDigest: packet.digest(),
                            expiresAt: expires, manifest: packet)
    }

    private func input(_ text: String) -> ManualInput {
        ManualInput(intakeId: "in_test", intakeRevision: 1, roomId: room.id,
                    spans: [.init(startUtf8: 0, endUtf8Exclusive: request.utf8.count, quote: request)],
                    source: text, manualCandidate: changed, requiredIdentifiers: ["total"])
    }

    func testPreviewRequiresExactBytesDeviceModeAndFreshGrant() throws {
        let manual = try preview(manifest())
        try manual.validate(input: input(source), room: room, deviceId: "dev_abc")
        XCTAssertThrowsError(try manual.validate(input: input(source.decomposedStringWithCanonicalMapping),
                                                room: room, deviceId: "dev_abc"))
        XCTAssertThrowsError(try manual.validate(input: input(source), room: room, deviceId: "dev_other"))
        let expired = try preview(manifest(), expires: "2001-01-01T00:00:00Z")
        XCTAssertThrowsError(try expired.validate(input: input(source), room: room, deviceId: "dev_abc"))
        let grant = try preview(manifest(native: true))
        try grant.manifest.validate(room: room, deviceId: "dev_abc")
        XCTAssertThrowsError(try grant.validate(input: input(source), room: room, deviceId: "dev_abc"))
    }

    func testPythonLimitsAndCanonicalExcerptSubstitution() throws {
        XCTAssertTrue(ManualInput.validNames(["_a", "calculate_2"]))
        for names in [["if"], ["z", "z"], ["å"], ["two\n"], Array(repeating: "a", count: 9)] {
            XCTAssertFalse(ManualInput.validNames(names))
        }
        XCTAssertTrue(ManualInput.validText(String(repeating: "é", count: 16384)))
        for text in ["\u{0}", "a\u{202E}", " ", String(repeating: "é", count: 16385)] {
            XCTAssertFalse(ManualInput.validText(text))
        }
        let exact = Span(startUtf8: 0, endUtf8Exclusive: 2, quote: "é")
        let intake = Intake(intakeId: "in_test", text: exact.quote, intent: "request", createdAt: "", route: "private",
                            revision: 1, candidateRoomIds: [], spans: [exact], objectiveId: nil, roomId: nil)
        let edited = Span(startUtf8: 0, endUtf8Exclusive: 2, quote: "e\u{301}")
        let altered = ManualInput(intakeId: intake.id, intakeRevision: 1, roomId: room.id, spans: [edited],
                                  source: source, manualCandidate: changed, requiredIdentifiers: [])
        XCTAssertThrowsError(try altered.validate(against: intake, room: room))
    }

    func testUnicodeSpacesRoundTripWithoutChangingAByte() throws {
        let text = "# A\u{00a0}B\u{3000}C\u{2009}D\r\n" + source
        XCTAssertTrue(ManualInput.validText(text))
        for separator in ["\u{2028}", "\u{2029}", "\u{0085}", "\u{001b}", "\u{200b}"] {
            XCTAssertFalse(ManualInput.validText("# valid" + separator + "text"))
        }
        let body = try Mutation("/proposal/v1/previews", input(text)).body
        let packet = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let decoded = try XCTUnwrap(packet["source"] as? String)
        XCTAssertTrue(decoded.utf8.elementsEqual(text.utf8))
        XCTAssertNotEqual(Data(decoded.utf8).fingerprint, Data(text.replacingOccurrences(of: "\u{00a0}", with: " ").utf8).fingerprint)
    }

    private func goal(_ state: String = "checked", mode: String = "manual") -> Proposal {
        Proposal(proposalId: "pr_test", roomId: room.id, mode: mode, state: state, stopState: "active",
                 status: "Checked", providerState: "not_started", billingState: "not_applicable", createdAt: "",
                 updatedAt: "", revision: 1, canStop: false, timeline: [], receiptId: "rc_test")
    }

    private func receipt(proposal: String = "pr_test", omit: Bool = false, badDiff: Bool = false,
                         candidate: String? = nil, result: String = "pass") throws -> ProposalReceipt {
        let packet = manifest()
        let names = omit ? ["candidate_syntax"] : packet.checks
        return try ProposalReceipt(receiptId: "rc_test", proposalId: proposal, mode: "manual", state: "checked",
                                   summary: "Syntax only", manifestDigest: packet.digest(), sourceDigest: packet.sourceDigest,
                                   candidateDigest: Data((candidate ?? changed).utf8).fingerprint, candidate: candidate ?? changed,
                                   diff: badDiff ? "changed" : diff, diffDigest: Data(diff.utf8).fingerprint,
                                   checks: names.map { .init(name: $0, result: result, evidence: "Parsed.") },
                                   limitations: ["Behavior untested."], providerState: "not_started",
                                   billingState: "not_applicable", applied: false)
    }

    func testEvidenceRejectsSubstitutionAndMissingOrFailedChecks() throws {
        try receipt().validate(for: goal(), manifest: manifest())
        for bad in try [receipt(proposal: "pr_other"), receipt(omit: true), receipt(badDiff: true),
                        receipt(candidate: "pass"), receipt(result: "fail")] {
            XCTAssertThrowsError(try bad.validate(for: goal(), manifest: manifest()))
        }
    }

    func testFailedEvidenceWithAndWithoutCandidateCannotBecomeChecked() throws {
        func response(_ text: String?, _ packet: ProposalManifest, state: String = "failed",
                      check: String = "fail", omitted: Bool = false) throws -> ProposalReceipt {
            let entries = omitted ? [] : packet.checks.map {
                ProposalReceipt.Check(name: $0, result: check, evidence: "Inspected.")
            }
            return try ProposalReceipt(receiptId: "rc_test", proposalId: "pr_test", mode: packet.mode, state: state,
                summary: "Stopped at syntax", manifestDigest: packet.digest(), sourceDigest: packet.sourceDigest,
                candidateDigest: text.map { Data($0.utf8).fingerprint } ?? "", candidate: text,
                diff: "", diffDigest: Data().fingerprint, checks: entries, limitations: packet.limitations,
                providerState: "not_started", billingState: "not_applicable", applied: false)
        }
        let manual = manifest(), native = manifest(native: true)
        let failed = goal("failed")
        try response(nil, manual).validate(for: failed, manifest: manual)
        try response(nil, manual, omitted: true).validate(for: failed, manifest: manual)
        try response(changed, manual).validate(for: failed, manifest: manual)
        try response(source, native).validate(for: goal("failed", mode: "codex"), manifest: native)
        try response("def bad(", native).validate(for: goal("failed", mode: "codex"), manifest: native)
        XCTAssertThrowsError(try response("def bad(", manual).validate(for: failed, manifest: manual))
        XCTAssertThrowsError(try response(changed, manual, check: "pass").validate(for: failed, manifest: manual))
        XCTAssertThrowsError(try response(changed, manual, state: "checked", check: "pass")
            .validate(for: goal(), manifest: manual))
    }

    func testContractOnlyPartialFailureReportsStayFailed() throws {
        let packet = manifest()
        func failure(_ entries: [(String, String)], for packet: ProposalManifest) throws -> ProposalReceipt {
            try ProposalReceipt(receiptId: "rc_test", proposalId: "pr_test", mode: "manual", state: "failed",
                summary: "Incomplete", manifestDigest: packet.digest(), sourceDigest: packet.sourceDigest,
                candidateDigest: "", candidate: nil, diff: "", diffDigest: Data().fingerprint,
                checks: entries.map { .init(name: $0.0, result: $0.1, evidence: "Stopped at syntax.") },
                limitations: packet.limitations, providerState: "not_started", billingState: "not_applicable", applied: false)
        }
        let partial = [[("source_syntax", "fail")],
                       [("source_syntax", "pass"), ("candidate_syntax", "fail")],
                       [("source_syntax", "inconclusive")]]
        for entries in partial {
            let proof = try failure(entries, for: packet)
            try proof.validate(for: goal("failed"), manifest: packet)
            XCTAssertFalse(proof.hasAllObservations(for: packet))
            XCTAssertThrowsError(try proof.validate(for: goal(), manifest: packet))
        }
        let replacesRequired = try failure([("source_syntax", "pass"), ("candidate_syntax", "fail"), ("extra", "pass")], for: packet)
        try replacesRequired.validate(for: goal("failed"), manifest: packet)
        XCTAssertFalse(replacesRequired.hasAllObservations(for: packet))
        let expanded = manifest(extraChecks: ["approved_extra"])
        let three = [("source_syntax", "pass"), ("candidate_syntax", "fail"), ("identifiers", "inconclusive")]
        let absent = try failure(three + [("another", "pass")], for: expanded)
        try absent.validate(for: goal("failed"), manifest: expanded)
        XCTAssertFalse(absent.hasAllObservations(for: expanded))
        let complete = try failure(three + [("approved_extra", "pass")], for: expanded)
        try complete.validate(for: goal("failed"), manifest: expanded)
        XCTAssertTrue(complete.hasAllObservations(for: expanded))
        XCTAssertThrowsError(try complete.validate(for: goal(), manifest: expanded))
        for entries in [[("source_syntax", "pass")], [("source_syntax", "fail"), ("source_syntax", "fail")],
                        [("", "fail")], [(" ", "inconclusive")], [("source_syntax", "success")],
                        [("source_syntax", "fail"), (" SOURCE_SYNTAX", "fail")]] {
            XCTAssertThrowsError(try failure(entries, for: packet).validate(for: goal("failed"), manifest: packet))
        }
    }

    func testProjectListIncludesOnlyCurrentRoomProposals() {
        XCTAssertEqual(room.activity(objectives: [], proposals: [goal()]), "Structure checked. Behavior untested.")
        let other = Room(roomId: "room_ios", name: "Atlas iOS", visibility: "solo",
                         template: "starter", audienceEpoch: 1, bots: [])
        XCTAssertEqual(other.activity(objectives: [], proposals: [goal()]), "No work yet")
    }

    func testProposalEndpointsAreSeparateAndNeverAcceptAPathFromAFile() throws {
        let endpoint = try Endpoint("https://studio.local:8766")
        let command = try Mutation("/proposal/v1/previews", input(source))
        let request = try endpoint.request(command.path, token: UUID().uuidString, mutation: command)
        XCTAssertEqual(request.url?.path, command.path)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: command.body) as? [String: Any])
        XCTAssertEqual(object["participant_device_ids"] as? [String], [])
        XCTAssertNil(object["filename"])
        XCTAssertNil(object["path"])
        XCTAssertEqual(object["mode"] as? String, "manual")
        XCTAssertThrowsError(try endpoint.request("/proposal/v1/proposals/../patch", token: "unused", mutation: nil))
        XCTAssertFalse(ProposalCapabilities(version: "proposal/1", nativeDetail: "", model: "gpt-6.3-astra",
                                           effort: "xhigh", manualAvailable: true, nativeAvailable: true,
                                           canInvite: true).phoneProfile)
    }

    @MainActor func testRejectedRevokeDoesNotForgetCredentialsOrClaimSuccess() async {
        let vault = MemoryVault()
        let store = Workspace(vault: vault, transport: Script([.failure(.offline), .failure(.denied)]))
        await store.wake()
        await store.revoke()
        XCTAssertNotNil(vault.state)
        XCTAssertTrue(store.locked)
        XCTAssertFalse(store.notice?.contains("was revoked") == true)
    }
}
