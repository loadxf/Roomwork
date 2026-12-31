import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(UIKit)
import UIKit
#endif
@testable import Roomwork

final class RecoveryTests: XCTestCase {
    func testSpecialistsCompareEffectiveNamesButPreserveUserBytes() throws {
        let inbox: Inbox = try Service.decode(fixture("snapshot"))
        for (a, b) in [("PM", ""), ("Owner", ""), ("Ari", "ari"), ("Checker", ""),
                       ("Ｃｈｅｃｋｅｒ", "Lee"), ("Ari", "coder"), ("PM ", "B"), (" Ari", "B"),
                       ("A\tB", ""), ("A\nB", ""), ("A\u{200B}ri", ""), ("A  B", "a\u{00a0}b"),
                       ("é", "e\u{301}"), ("Straße", "STRASSE"), ("", "ＰＭ"), (String(repeating: "x", count: 65), "")] {
            let input = NewRoom(name: "New", coderName: a.isEmpty ? nil : a, checkerName: b.isEmpty ? nil : b)
            XCTAssertNotNil(input.issue(in: inbox.rooms), a)
        }
        for (a, b) in [("", ""), ("Ari", "Lee"), ("Coder", "Checker"), ("e\u{301}", "è"), ("A　 B", "C")] {
            let input = NewRoom(name: "New", coderName: a.isEmpty ? nil : a, checkerName: b.isEmpty ? nil : b)
            XCTAssertNil(input.issue(in: inbox.rooms))
            let command = try Mutation("/rooms", input)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: command.body) as? [String: String])
            XCTAssertTrue((body["coder_name"] ?? "").utf8.elementsEqual(a.utf8))
        }
        XCTAssertNotNil(NewRoom(name: "ＡTLAS　web", coderName: nil, checkerName: nil).issue(in: inbox.rooms))
    }

    @MainActor func testLegacyAmbiguousRoomCannotSendWhileOtherRoomsStillWork() async throws {
        var input = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("snapshot")) as? [String: Any])
        var rooms = try XCTUnwrap(input["rooms"] as? [[String: Any]])
        var bots = try XCTUnwrap(rooms[0]["bots"] as? [[String: Any]])
        bots[0]["name"] = "ＰＭ"
        rooms[0]["bots"] = bots
        input["rooms"] = rooms
        let script = Script([.success(try JSONSerialization.data(withJSONObject: input))])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        let data = try XCTUnwrap(store.inbox)
        XCTAssertFalse(data.rooms[0].clearAudience)
        XCTAssertTrue(data.rooms[1].clearAudience)
        let preview = await store.preview(data.intakes[0], room: data.rooms[0], selected: [0, 29])
        XCTAssertNil(preview)
        let posted = await store.commit {
            try Mutation("/rooms/\(data.rooms[0].id)/notes", NoteInput(text: "Private", audienceEpoch: 1))
        }
        XCTAssertFalse(posted)
        XCTAssertNil(store.local?.pending)
        XCTAssertEqual(script.requests.count, 1)
        XCTAssertTrue(store.writable)
        XCTAssertNotNil(store.notice)
    }

    @MainActor func testMissingIndividualResourceNeverLocksOtherWorkOrReplays() async throws {
        let start = try fixture("snapshot")
        for action in ["receipt", "item", "preview", "decision"] {
            let vault = MemoryVault()
            let script = Script([.success(start)])
            let store = Workspace(vault: vault, transport: script)
            await store.wake()
            let inbox = try XCTUnwrap(store.inbox)
            let item = inbox.intakes[0]
            let room = inbox.rooms[0]
            let selection: Set<Int> = [0, 29]
            if action == "decision" { script.replies.append(.success(try fixture("preview"))) }
            script.replies.append(.failure(.denied))
            switch action {
            case "receipt":
                let goal: Objective = try Service.decode(fixture("verified"))
                let result = await store.proof(goal)
                XCTAssertNil(result)
            case "item":
                let result = await store.commit { try Mutation("/private/items", ["text": "New item"]) }
                XCTAssertFalse(result)
            case "preview":
                let packet = await store.preview(item, room: room, selected: selection)
                XCTAssertNil(packet)
            default:
                let packet = await store.preview(item, room: room, selected: selection)
                let accepted = await store.decide(try XCTUnwrap(packet), intake: item, room: room,
                                                  selected: selection, approve: true)
                XCTAssertFalse(accepted)
            }
            XCTAssertTrue(store.writable, action)
            XCTAssertNotNil(store.inbox, action)
            XCTAssertNotNil(store.notice, action)
            XCTAssertNil(vault.state?.pending)
            XCTAssertNil(vault.state?.decision)
            let count = script.requests.count
            script.replies.append(.success(start))
            await store.wake()
            XCTAssertTrue(store.writable)
            XCTAssertEqual(script.requests.count, count + 1)
            XCTAssertEqual(script.requests.last?.httpMethod, "GET")
        }
    }

    private func revision(_ file: String, attempt: Int) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture(file)) as? [String: Any])
        var goals = try XCTUnwrap(object["objectives"] as? [[String: Any]])
        goals[0]["revision"] = attempt * 2 - 1
        goals[0]["attempt"] = attempt
        object["objectives"] = goals
        return try JSONSerialization.data(withJSONObject: object)
    }

    @MainActor func testRoomStopUsesNewerExactFenceAndNeverFollowsNextAttempt() async throws {
        let old = try fixture("released")
        let vault = MemoryVault()
        let script = Script([.success(old), .success(try revision("room", attempt: 2)), .failure(.offline)])
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        let prior = try XCTUnwrap(store.inbox?.objectives.first)
        await store.loadRoom("room_web")
        let current = try XCTUnwrap(store.rooms["room_web"]?.objectives.first)
        await store.refresh()
        await store.stop(prior)
        XCTAssertTrue(store.pending.isEmpty)
        await store.stop(current)
        let queued = try XCTUnwrap(store.pending.first)
        XCTAssertEqual(queued.revision, 3)
        script.replies = [.success(try revision("released", attempt: 3)), .failure(.stale)]
        await store.wake()
        let post = try XCTUnwrap(script.requests.last)
        XCTAssertEqual(post.httpBody, queued.command.body)
        XCTAssertEqual(post.value(forHTTPHeaderField: "Idempotency-Key"), queued.command.id)
        XCTAssertEqual(store.local?.rejectedStops?.first?.revision, 3)
        XCTAssertTrue(store.pending.isEmpty)
        await store.stop(current)
        XCTAssertEqual(script.requests.filter { $0.httpMethod == "POST" }.count, 1)
    }

    @MainActor func testMissingRoomTargetAndRootDenialFailClosed() async throws {
        let original = try fixture("released")
        var room = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("room")) as? [String: Any])
        room["objectives"] = []
        let script = Script([.success(original), .success(try JSONSerialization.data(withJSONObject: room)),
                             .failure(.offline), .failure(.denied)])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        let goal = try XCTUnwrap(store.inbox?.objectives.first)
        await store.loadRoom("room_web")
        await store.refresh()
        await store.stop(goal)
        XCTAssertTrue(store.pending.isEmpty)
        await store.refresh()
        XCTAssertTrue(store.locked)
        XCTAssertNil(store.inbox)
        XCTAssertTrue(store.rooms.isEmpty)
    }

    #if DEBUG && targetEnvironment(simulator) && !SWIFT_PACKAGE
    func testLaunchMarkerRetriesAfterFailureAndCreatesCachesOnlyOnce() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let caches = base.appendingPathComponent("Library/Caches")
        var marker = LaunchMarker()
        let id = UUID()
        try Data().write(to: base)
        XCTAssertThrowsError(try marker.write(in: caches, id: id))
        XCTAssertFalse(marker.emitted)
        let other = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try marker.write(in: other, id: id)
        XCTAssertTrue(marker.emitted)
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent(id.uuidString)), Data("ready".utf8))
        let duplicate = UUID()
        try marker.write(in: other, id: duplicate)
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.appendingPathComponent(duplicate.uuidString).path))
    }

    @MainActor func testLiteralEditorDisablesSubstitutionsAndKeepsPastedBytes() {
        let editor = UITextView()
        LiteralEditor.configure(editor)
        XCTAssertEqual(editor.smartQuotesType, .no)
        XCTAssertEqual(editor.smartDashesType, .no)
        XCTAssertEqual(editor.smartInsertDeleteType, .no)
        XCTAssertEqual(editor.autocorrectionType, .no)
        XCTAssertEqual(editor.autocapitalizationType, .none)
        let value = "s = \"'--'\"\r\n# e\u{301}"
        editor.text = value
        XCTAssertTrue(editor.text.utf8.elementsEqual(value.utf8))
    }

    func testProtectedPhoneJournalRoundTripAndMissingFileRecoveryWithoutKeychain() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        let vault = PhoneVault(testDirectory: base)
        var state = try XCTUnwrap(MemoryVault().state)
        state.drafts["draft"] = "synthetic text"
        state.bindings = ["pr_one": ApprovalBinding("digest", connection: state.connection)]
        state.rejectedStops = [RejectedStop(id: "pr_one", revision: 4)]
        try vault.save(state)
        let file = base.appendingPathComponent("journal")
        let bytes = try Data(contentsOf: file)
        XCTAssertNil(bytes.range(of: Data("synthetic text".utf8)))
        let loaded = try XCTUnwrap(vault.load())
        XCTAssertEqual(loaded.drafts, state.drafts)
        XCTAssertEqual(loaded.bindings?["pr_one"]?.digest, "digest")
        XCTAssertEqual(loaded.rejectedStops?.first?.revision, 4)
        try FileManager.default.moveItem(at: file, to: base.appendingPathComponent("preserved"))
        XCTAssertThrowsError(try vault.load()) { XCTAssertEqual($0 as? Failure, .orphanedCredential) }
    }
    #endif
    func testLiteralFileStateRejectsBadReplacementButCancelPreservesExactBytes() throws {
        var file = PythonBuffer()
        let literal = "print(\"--don't --\")\r\n# e\u{301}\r\npass"
        try file.accept(Data(literal.utf8))
        XCTAssertTrue(file.fromFile)
        XCTAssertTrue(file.text.utf8.elementsEqual(literal.utf8))
        file.importFailed(cancelled: true)
        XCTAssertTrue(file.text.utf8.elementsEqual(literal.utf8))
        XCTAssertTrue(file.summary.contains("2 CRLF"))
        XCTAssertTrue(file.summary.contains("no final newline"))
        XCTAssertThrowsError(try file.accept(Data([0xff])))
        XCTAssertTrue(file.text.isEmpty)
        XCTAssertFalse(file.fromFile)
        XCTAssertTrue(file.rejectedImport)
        file.edit("\u{2028}")
        XCTAssertTrue(file.rejectedImport)
        file.edit("x = 'a--b'\n")
        XCTAssertFalse(file.rejectedImport)
        XCTAssertTrue(file.summary.contains("ends in LF"))
        file.importFailed(cancelled: false)
        XCTAssertTrue(file.text.isEmpty)
    }

    func testHTTPStatusHeadersAndCrossOriginRejection() throws {
        let endpoint = try Endpoint("https://studio.local:8766")
        let request = try endpoint.request("/proposal/v1/proposals/pr_one/receipts/rc_one/patch",
                                           token: UUID().uuidString, mutation: nil)
        let headers = ["Content-Type": "text/plain; charset=utf-8", "Content-Disposition": "attachment; filename=\"proposal.patch\""]
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        for (status, fault) in [(302, Failure.insecure), (401, .unauthorized), (403, .denied), (404, .denied),
                                (409, .stale), (422, .policy), (503, .runner)] {
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status, httpVersion: nil, headerFields: headers))
            XCTAssertThrowsError(try HTTPS.validate(response, for: request)) { XCTAssertEqual($0 as? Failure, fault) }
        }
        let url = try XCTUnwrap(request.url)
        let other = try XCTUnwrap(URL(string: "https://other.invalid:8766"))
        for (target, fields) in [(url, headers), (url, ["Content-Type": "text/plain"]), (other, headers)] {
            let response = try XCTUnwrap(HTTPURLResponse(url: target, statusCode: 200, httpVersion: nil, headerFields: fields))
            if target == url && fields == headers { XCTAssertNoThrow(try HTTPS.validate(response, for: request)) }
            else { XCTAssertThrowsError(try HTTPS.validate(response, for: request)) }
        }
        let task = URLSession.shared.dataTask(with: request)
        HTTPS().urlSession(.shared, task: task,
                           willPerformHTTPRedirection: try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: [:])),
                           newRequest: URLRequest(url: other)) { redirected in XCTAssertNil(redirected) }
        task.cancel()
    }

    @MainActor func testAbandonRequiresRefreshAndCannotAffectPendingStops() async throws {
        let start = try fixture("snapshot")
        let script = Script([.success(start), .failure(.offline), .success(start)])
        let vault = MemoryVault()
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        await store.commit { try Mutation("/private/items", ["text": "Check"]) }
        let command = try XCTUnwrap(store.local?.pending)
        let stop = try Mutation("/proposal/v1/proposals/pr_one/stops", ["expected_revision": 4])
        vault.state?.stops = [PendingStop(goalId: "pr_one", revision: 4, command: stop)]
        store.abandon(command.id)
        XCTAssertNotNil(store.local?.pending)
        script.replies.append(.failure(.runner))
        await store.wake()
        store.abandon("wrong")
        XCTAssertNotNil(store.local?.pending)
        store.abandon(command.id)
        XCTAssertNil(vault.state?.pending)
        XCTAssertEqual(vault.state?.stops.first?.command.id, stop.id)
        XCTAssertEqual(script.requests.filter { $0.url?.path == "/local/v1/private/items" }.count, 1)
    }

    @MainActor func testOrphanedJournalDoesNotReuseOrEraseEarlierPairing() async {
        final class Missing: Vault {
            func load() throws -> LocalState? { throw Failure.orphanedCredential }
            func save(_ state: LocalState) { XCTFail("Must not replace the pairing") }
            func clear() { XCTFail("Must not reset automatically") }
        }
        let store = Workspace(vault: Missing(), transport: Script([]))
        await store.wake()
        XCTAssertTrue(store.locked)
        XCTAssertNil(store.local)
        XCTAssertEqual(store.notice, Failure.orphanedCredential.message)
        XCTAssertNotEqual(store.notice, Failure.storage.message)
    }

    @MainActor func testLostNoteRequiresDestinationReadBeforeAbandoningRetry() async throws {
        let start = try fixture("released")
        let script = Script([.success(start), .failure(.offline), .success(start), .success(try fixture("room"))])
        let vault = MemoryVault()
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        await store.commit { try Mutation("/rooms/room_web/notes", NoteInput(text: "Check", audienceEpoch: 1)) }
        let id = try XCTUnwrap(vault.state?.pending?.id)
        await store.refresh()
        store.abandon(id)
        XCTAssertNotNil(vault.state?.pending)
        await store.loadRoom("room_web")
        store.abandon(id)
        XCTAssertNil(vault.state?.pending)
        XCTAssertEqual(script.requests.filter { $0.httpMethod == "POST" }.count, 1)
    }

    @MainActor func testResourceDeniedRevocationNeverClaimsItSucceededOrLocksOutRecovery() async throws {
        let vault = MemoryVault()
        let script = Script([.success(try fixture("snapshot")), .failure(.denied)])
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        await store.revoke()
        XCTAssertNotNil(vault.state)
        XCTAssertTrue(store.notice?.contains("Revocation unconfirmed") == true)
        XCTAssertFalse(store.locked)
    }

    private var caps: Data {
        Data(#"{"version":"proposal/1","manual_available":true,"native_available":false,"native_detail":"Off","model":"gpt-6.3-astra","effort":"xhigh","can_invite":false}"#.utf8)
    }

    private var active: Data {
        Data(#"{"proposals":[{"proposal_id":"pr_live","room_id":"room_web","mode":"manual","state":"checking","stop_state":"active","status":"Checking","provider_state":"not_started","billing_state":"not_applicable","created_at":"","updated_at":"","revision":4,"can_stop":true,"timeline":[],"receipt_id":null}]}"#.utf8)
    }

    @MainActor func testOneDeniedProposalLeavesOtherStopAvailableAndInvalidatesOldRead() async throws {
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: active) as? [String: [[String: Any]]])
        let first = try XCTUnwrap(input["proposals"]?.first)
        var second = first
        second["proposal_id"] = "pr_other"
        let both = try JSONSerialization.data(withJSONObject: ["proposals": [first, second]])
        let script = Script([.success(try fixture("snapshot")), .success(caps), .success(both), .failure(.denied)])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        await store.refreshProposals()
        let denied = try XCTUnwrap(store.proposals.first { $0.id == "pr_live" })
        let other = try XCTUnwrap(store.proposals.first { $0.id == "pr_other" })
        let evidence = await store.inspect(denied)
        XCTAssertNil(evidence)
        XCTAssertEqual(store.proposals.map(\.id), ["pr_other"])
        XCTAssertFalse(store.current(denied))
        XCTAssertTrue(store.current(other))
        XCTAssertTrue(store.canPrepare)
        script.replies = [.success(caps), .success(both)]
        await store.refreshProposals()
        XCTAssertFalse(store.current(denied))
        let restored = try XCTUnwrap(store.proposals.first { $0.id == denied.id })
        XCTAssertTrue(store.current(restored))
        XCTAssertTrue(store.current(other))
        script.replies = [.failure(.denied)]
        await store.stopProposal(denied)
        XCTAssertEqual(script.requests.filter { $0.httpMethod == "POST" }.count, 0)
        await store.stopProposal(other)
        XCTAssertEqual(script.requests.last?.url?.path, "/proposal/v1/proposals/pr_other/stops")
        XCTAssertTrue(store.pending.isEmpty)
        XCTAssertEqual(store.proposals.map(\.id), ["pr_live"])
        XCTAssertEqual(store.local?.rejectedStops?.first?.revision, 4)
        script.replies = [.success(caps), .failure(.denied)]
        await store.refreshProposals()
        XCTAssertTrue(store.proposals.isEmpty)
        XCTAssertFalse(store.current(restored))
        XCTAssertFalse(store.canPrepare)
        XCTAssertFalse(store.locked)
    }

    @MainActor func testTerminalStopsDoNotReplayOrLockThePhone() async throws {
        let start = try fixture("released")
        for failure in [Failure.denied, .policy, .stale] {
            for proposal in [false, true] {
                let vault = MemoryVault()
                let script = Script([.success(start), .success(caps), .success(active), .failure(failure), .success(start), .success(start)])
                let store = Workspace(vault: vault, transport: script)
                await store.wake()
                await store.refreshProposals()
                if proposal {
                    let item = try XCTUnwrap(store.proposals.first)
                    await store.stopProposal(item)
                } else {
                    let item = try XCTUnwrap(store.inbox?.objectives.first)
                    await store.stop(item)
                }
                XCTAssertTrue(store.pending.isEmpty)
                XCTAssertTrue(store.writable)
                XCTAssertNotNil(store.notice)
                await store.wake()
                await store.refresh()
                XCTAssertTrue(store.writable)
                let outcome = try XCTUnwrap(store.local?.rejectedStops?.first)
                let target = try XCTUnwrap(store.inbox?.objectives.first?.id)
                XCTAssertEqual(outcome.id, proposal ? "proposal/pr_live" : target)
                store.acknowledgeStop(outcome)
                XCTAssertTrue(vault.state?.rejectedStops?.isEmpty == true)
                XCTAssertEqual(script.requests.filter { $0.httpMethod == "POST" }.count, 1)
            }
        }
    }

    @MainActor func testCapabilityFailureStillReadsAndStopsAuthorizedProposal() async throws {
        let start = try fixture("snapshot")
        for reply in [Result<Data, Failure>.failure(.runner), .success(Data("{}".utf8))] {
            let script = Script([.success(start), reply, .success(active), .failure(.offline)])
            let store = Workspace(vault: MemoryVault(), transport: script)
            await store.wake()
            await store.refreshProposals()
            XCTAssertFalse(store.canPrepare)
            let item = try XCTUnwrap(store.proposals.first)
            XCTAssertTrue(store.current(item))
            await store.stopProposal(item)
            XCTAssertEqual(store.pending.first?.revision, 4)
            XCTAssertEqual(script.requests.last?.url?.path, "/proposal/v1/proposals/pr_live/stops")
        }
    }

    @MainActor func testOfflineRoomPreservesStopButAuthorizationLossEvicts() async throws {
        let start = try fixture("released")
        let script = Script([.success(start), .success(try fixture("room")), .failure(.offline), .failure(.unauthorized)])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        await store.loadRoom("room_web")
        await store.loadRoom("room_web")
        XCTAssertTrue(store.offline)
        XCTAssertTrue(store.rooms["room_web"]?.objectives.first?.stoppable == true)
        await store.refresh()
        XCTAssertNil(store.inbox)
        XCTAssertTrue(store.rooms.isEmpty)
    }

    @MainActor func testStaleRoomAndAttemptsDisappearAfterShortGracePeriod() async throws {
        let script = Script([.success(try fixture("released")), .success(try fixture("room")), .failure(.offline),
                             .failure(.offline), .success(try fixture("released"))])
        var clock = Date()
        let store = Workspace(vault: MemoryVault(), transport: script, now: { clock })
        await store.wake()
        await store.loadRoom("room_web")
        clock.addTimeInterval(119)
        await store.refresh()
        XCTAssertNotNil(store.rooms["room_web"])
        let goal = try XCTUnwrap(store.inbox?.objectives.first)
        clock.addTimeInterval(2)
        await store.refresh()
        XCTAssertTrue(store.locked)
        XCTAssertNil(store.inbox)
        XCTAssertTrue(store.rooms.isEmpty)
        await store.stop(goal)
        XCTAssertTrue(store.pending.isEmpty)
        await store.refresh()
        XCTAssertTrue(store.writable)
        XCTAssertTrue(script.requests.allSatisfy { $0.httpMethod == "GET" })
    }

    @MainActor func testCancellationDuringProposalInspectionIsNotAnOfflineTransition() async throws {
        final class Cancelled: Transport {
            let setup: Script
            init(_ setup: Script) { self.setup = setup }
            func send(_ request: URLRequest) async throws -> Data {
                if setup.replies.isEmpty { throw CancellationError() }
                return try await setup.send(request)
            }
        }
        let script = Script([.success(try fixture("snapshot")), .success(caps), .success(active)])
        let store = Workspace(vault: MemoryVault(), transport: Cancelled(script))
        await store.wake()
        await store.refreshProposals()
        let item = try XCTUnwrap(store.proposals.first)
        _ = await store.inspect(item)
        XCTAssertTrue(store.current(item))
        XCTAssertFalse(store.offline)
    }

    @MainActor func testDeclineLossDoesNotHoldOtherRequests() async throws {
        let start = try fixture("snapshot")
        let vault = MemoryVault()
        let script = Script([.success(start), .success(try fixture("preview")), .failure(.offline), .success(start)])
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        let inbox = try XCTUnwrap(store.inbox)
        let item = inbox.intakes[0]
        let room = inbox.rooms[0]
        let spans: Set<Int> = [0, item.spans[1].id]
        let packet = await store.preview(item, room: room, selected: spans)
        let result = await store.decide(try XCTUnwrap(packet), intake: item, room: room, selected: spans, approve: false)
        XCTAssertFalse(result)
        await store.wake()
        XCTAssertNil(vault.state?.decision)
        XCTAssertTrue(store.writable)
        XCTAssertEqual(script.requests.filter { $0.url?.path.hasSuffix("/decision") == true }.count, 1)
    }

    func testAudienceRequiresActualUniqueRoomReaders() throws {
        let inbox: Inbox = try Service.decode(fixture("snapshot"))
        let spans = try inbox.intakes[0].selection([0,29])
        for audience in [["Owner", "PM", "Coder"], ["Owner", "PM", "Coder", "Checker", "Guest"],
                         ["Owner", "PM", "Coder", "Coder"], ["PM", "Owner", "Coder", "Checker"]] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("preview")) as? [String: Any])
            var manifest = try XCTUnwrap(object["manifest"] as? [String: Any])
            manifest["audience"] = audience
            object["manifest"] = manifest
            let preview: Roomwork.Preview = try Service.decode(JSONSerialization.data(withJSONObject: object))
            XCTAssertThrowsError(try preview.validate(room: inbox.rooms[0], spans: spans))
        }
    }

    @MainActor func testCancelledRoomReadDoesNotLoseConnection() async throws {
        final class Cancellable: Transport {
            let scripted: Script
            init(_ start: [Result<Data, Failure>]) { scripted = Script(start) }
            func send(_ request: URLRequest) async throws -> Data {
                if scripted.replies.isEmpty { throw URLError(.cancelled) }
                return try await scripted.send(request)
            }
        }
        let transport = Cancellable([.success(try fixture("released")), .success(try fixture("room"))])
        let store = Workspace(vault: MemoryVault(), transport: transport)
        await store.wake()
        await store.loadRoom("room_web")
        await store.loadRoom("room_web")
        XCTAssertFalse(store.offline)
        XCTAssertNotNil(store.rooms["room_web"])
    }

    @MainActor func testNewProfileAuthLossWipesAllPreviousEvidence() async throws {
        let script = Script([.success(try fixture("snapshot")), .success(caps), .success(active), .failure(.unauthorized)])
        let vault = MemoryVault()
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        await store.refreshProposals()
        XCTAssertEqual(store.proposals.count, 1)
        await store.refreshProposals()
        XCTAssertNil(vault.state)
        XCTAssertNil(store.inbox)
        XCTAssertTrue(store.proposals.isEmpty)
    }

    @MainActor func testServerRefusalLeavesNewRoomCorrectable() async throws {
        let start = try fixture("snapshot")
        for outcome in [Failure.policy, Failure.stale] {
            let script = Script([.success(start), .failure(outcome)])
            let store = Workspace(vault: MemoryVault(), transport: script)
            await store.wake()
            let room = NewRoom(name: "New", coderName: "Ari", checkerName: "Lee")
            let result = await store.commit { try Mutation("/rooms", room) }
            XCTAssertFalse(result)
            XCTAssertTrue(store.notice?.contains("specialist names") == true)
            XCTAssertTrue(store.writable)
            XCTAssertNil(store.local?.pending)
        }
    }

    @MainActor func testDeniedRoomCannotStopUntilReauthorized() async throws {
        let start = try fixture("released")
        let script = Script([.success(start), .failure(.denied), .success(start), .success(try fixture("room"))])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        let goal = try XCTUnwrap(store.inbox?.objectives.first)
        await store.loadRoom(goal.roomId)
        await store.refresh()
        XCTAssertFalse(store.canStop(goal))
        let submitted = await store.commit {
            try Mutation("/rooms/\(goal.roomId)/notes", NoteInput(text: "Keep private", audienceEpoch: 1))
        }
        XCTAssertFalse(submitted)
        XCTAssertNil(store.local?.pending)
        XCTAssertEqual(script.requests.filter { $0.httpMethod == "POST" }.count, 0)
        await store.loadRoom(goal.roomId)
        XCTAssertTrue(store.canStop(goal))
    }

    @MainActor func testOverlappingRoomReadCannotOverrideNewerStopFence() async throws {
        actor Overlap: Transport {
            let inbox: Data
            let newer: Data
            let started: AsyncStream<Void>.Continuation
            var first: CheckedContinuation<Data, Never>?
            init(inbox: Data, newer: Data, started: AsyncStream<Void>.Continuation) {
                self.inbox = inbox
                self.newer = newer
                self.started = started
            }
            func send(_ request: URLRequest) async throws -> Data {
                if request.url?.path == "/local/v1/private/snapshot" { return inbox }
                if first != nil { return newer }
                return await withCheckedContinuation { continuation in
                    first = continuation
                    started.yield(())
                }
            }
            func finish(_ old: Data) { first?.resume(returning: old); first = nil }
        }
        let (stream, started) = AsyncStream<Void>.makeStream()
        let transport = try Overlap(inbox: fixture("released"), newer: revision("room", attempt: 2), started: started)
        let store = Workspace(vault: MemoryVault(), transport: transport)
        await store.wake()
        let old = try XCTUnwrap(store.inbox?.objectives.first)
        let slow = Task { await store.loadRoom(old.roomId) }
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        await store.loadRoom(old.roomId)
        await transport.finish(try fixture("room"))
        await slow.value
        let latest = try XCTUnwrap(store.rooms[old.roomId]?.objectives.first)
        XCTAssertEqual(latest.revision, 3)
        XCTAssertTrue(store.canStop(latest))
        XCTAssertFalse(store.canStop(old))
    }

    @MainActor func testLostProposalStopResumesOnlyOriginalFenceAndThenRevokes() async throws {
        let start = try fixture("snapshot")
        let script = Script([.success(start), .success(caps), .success(active), .failure(.offline),
                             .success(start), .failure(.stale), .success(Data(#"{"revoked":true}"#.utf8))])
        let vault = MemoryVault()
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        await store.refreshProposals()
        let proposal = try XCTUnwrap(store.proposals.first)
        await store.stopProposal(proposal)
        XCTAssertTrue(store.offline)
        XCTAssertEqual(store.pending.first?.revision, 4)
        await store.wake()
        let posts = script.requests.filter { $0.httpMethod == "POST" }
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts.first?.url, posts.last?.url)
        XCTAssertEqual(posts.first?.httpBody, posts.last?.httpBody)
        XCTAssertEqual(posts.first?.allHTTPHeaderFields, posts.last?.allHTTPHeaderFields)
        XCTAssertEqual(store.local?.rejectedStops?.first?.revision, 4)
        XCTAssertTrue(store.pending.isEmpty)
        await store.revoke()
        XCTAssertNil(vault.state)
    }

    func testRoleKeysCannotImpersonateOwnerOrPM() {
        let room = Room(roomId: "room_x", name: "Demo", visibility: "solo", template: "starter", audienceEpoch: 1,
                        bots: [.init(botId: "bot_a", name: "PM", role: "coder"),
                               .init(botId: "bot_b", name: "Owner", role: "checker")])
        XCTAssertNil(room.specialist("Owner"))
        XCTAssertNil(room.specialist("PM"))
        XCTAssertEqual(room.specialist("Coder")?.id, "bot_a")
        XCTAssertEqual(room.specialist("Checker")?.id, "bot_b")
    }

    @MainActor func testApprovedDigestSurvivesRelaunchAndRejectsAlternateConsistentEvidence() async throws {
        let start = try fixture("snapshot")
        let inbox: Inbox = try Service.decode(start)
        let room = inbox.rooms[0], intake = inbox.intakes[0]
        let input = ManualInput(intakeId: intake.id, intakeRevision: intake.revision, roomId: room.id,
                                spans: try intake.selection([0, 29]), source: "s = 123\n",
                                manualCandidate: "s = '00123'\n", requiredIdentifiers: [])
        let checks = ["source_syntax", "candidate_syntax", "identifiers", "extra"]
        func packet(_ instruction: String) -> ProposalManifest {
            ProposalManifest(version: "proposal/1", roomId: room.id, roomName: room.name, audienceEpoch: room.audienceEpoch,
                             participants: [.init(deviceId: "dev_abc", name: "Test phone")],
                             mode: "manual", filename: "source.py", source: input.source,
                             sourceDigest: Data(input.source.utf8).fingerprint, manualCandidate: input.manualCandidate,
                             releasedText: input.released, requiredIdentifiers: [], pmAdditions: [instruction],
                             provider: "None", model: nil, effort: nil, payer: "No provider",
                             permissions: ["Inspect"], checks: checks, limitations: ["No behavior test"])
        }
        let approved = packet("Check structure"), alternate = packet("Changed instructions")
        let preview = try ProposalPreview(grantId: "gr_a", nonce: UUID().uuidString, manifestDigest: approved.digest(),
                                          expiresAt: "2099-01-01T00:00:00Z", manifest: approved)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let diff = "-s = 123\n+s = '00123'\n"
        func proof(_ manifest: ProposalManifest) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "receipt_id": "rc_one", "proposal_id": "pr_live", "mode": "manual", "state": "checked",
                "summary": "Structure", "manifest_digest": manifest.digest(), "source_digest": manifest.sourceDigest,
                "candidate_digest": Data(input.manualCandidate.utf8).fingerprint, "candidate": input.manualCandidate,
                "diff": diff, "diff_digest": Data(diff.utf8).fingerprint, "limitations": manifest.limitations,
                "checks": checks.map { ["name": $0, "result": "pass", "evidence": "Parsed"] },
                "provider_state": "not_started", "billing_state": "not_applicable", "applied": false
            ])
        }
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: active) as? [String: [[String: Any]]])
        var row = try XCTUnwrap(list["proposals"]?.first)
        let decision = try JSONSerialization.data(withJSONObject: ["proposal": row])
        row["state"] = "checked"
        row["can_stop"] = false
        row["receipt_id"] = "rc_one"
        let checked = try JSONSerialization.data(withJSONObject: ["proposals": [row]])
        let vault = MemoryVault()
        let script = Script([.success(start), .success(caps), .success(active), .success(decision), .success(start),
                             .success(caps), .success(checked), .success(start), .failure(.runner), .success(checked),
                             .success(try encoder.encode(approved)), .success(try proof(approved)), .success(Data(diff.utf8)),
                             .success(try encoder.encode(alternate))])
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        await store.refreshProposals()
        let accepted = await store.decideManual(preview, input: input, room: room, approve: true)
        XCTAssertTrue(accepted)
        XCTAssertEqual(vault.state?.bindings?["pr_live"]?.digest, preview.manifestDigest)
        let journal = String(decoding: try encoder.encode(vault.state), as: UTF8.self)
        XCTAssertFalse(journal.contains(preview.nonce))
        XCTAssertFalse(journal.contains("00123"))
        await store.wake()
        await store.refreshProposals()
        XCTAssertFalse(store.canPrepare)
        let item = try XCTUnwrap(store.proposals.first)
        let inspected = await store.inspect(item)
        let original = try XCTUnwrap(inspected)
        XCTAssertTrue(original.approvedHere)
        let patch = await store.exportPatch(item, detail: original)
        XCTAssertEqual(patch, Data(diff.utf8))
        let receipt: ProposalReceipt = try Service.decode(proof(alternate))
        try receipt.validate(for: item, manifest: alternate)
        let swapped = await store.inspect(item)
        XCTAssertNil(swapped)
        let forged = ProposalDetail(observation: item.observation, manifest: alternate, receipt: receipt, approvedHere: true)
        let blocked = await store.exportPatch(item, detail: forged)
        XCTAssertNil(blocked)
        XCTAssertEqual(store.notice, Failure.proof.message)
        XCTAssertTrue(script.replies.isEmpty)
        vault.state?.bindings = nil
        script.replies = [.success(start), .success(caps), .success(checked),
                          .success(try encoder.encode(approved)), .success(try proof(approved))]
        await store.wake()
        await store.refreshProposals()
        let staleRead = await store.inspect(item)
        XCTAssertNil(staleRead)
        let refreshed = try XCTUnwrap(store.proposals.first)
        let prior = await store.inspect(refreshed)
        XCTAssertEqual(prior?.approvedHere, false)
        let staleExport = await store.exportPatch(refreshed, detail: original)
        XCTAssertNil(staleExport)
        XCTAssertTrue(script.replies.isEmpty)
        script.replies = [.failure(.denied)]
        let deniedExport = await store.exportPatch(refreshed, detail: try XCTUnwrap(prior))
        XCTAssertNil(deniedExport)
        XCTAssertTrue(store.proposals.isEmpty)
        XCTAssertTrue(store.writable)
        script.replies = [.success(caps), .success(checked), .success(try encoder.encode(approved)), .failure(.denied)]
        await store.refreshProposals()
        let returned = try XCTUnwrap(store.proposals.first)
        let reused = await store.exportPatch(returned, detail: try XCTUnwrap(prior))
        XCTAssertNil(reused)
        XCTAssertEqual(script.replies.count, 2)
        let lostReceipt = await store.inspect(returned)
        XCTAssertNil(lostReceipt)
        XCTAssertTrue(store.proposals.isEmpty)
        XCTAssertTrue(store.canPrepare)
        XCTAssertTrue(script.replies.isEmpty)
    }

    @MainActor func testVaultRetryReloadsPairingAndPreservesWarningUntilAuthorized() async throws {
        final class Unavailable: Vault {
            var loads = 0
            func load() throws -> LocalState? {
                loads += 1
                if loads == 1 { throw Failure.storage }
                return MemoryVault().state
            }
            func save(_ state: LocalState) { XCTFail("Unexpected write") }
            func clear() { XCTFail("Unexpected reset") }
        }
        let vault = Unavailable()
        let transport = HeldSnapshot()
        let store = Workspace(vault: vault, transport: transport)
        store.setRecoveryActive(true)
        XCTAssertNil(store.recoveryRequest)
        XCTAssertFalse(store.accessChecked)
        await store.wake()
        XCTAssertNil(store.local)
        XCTAssertTrue(store.vaultFailure)
        XCTAssertTrue(store.locked)
        let request = try XCTUnwrap(store.recoveryRequest)
        let retry = Task { await store.retryAccess(request) }
        await fulfillment(of: [transport.started], timeout: 3)
        XCTAssertEqual(vault.loads, 2)
        XCTAssertNotNil(store.local)
        XCTAssertTrue(store.refreshing && store.locked && store.accessChecked)
        XCTAssertEqual(store.notice, Failure.storage.message)
        XCTAssertNil(store.recoveryRequest)
        await store.retryAccess(request)
        XCTAssertEqual(vault.loads, 2)
        await transport.finish(try fixture("snapshot"))
        await retry.value
        XCTAssertTrue(store.writable)
        XCTAssertNil(store.notice)
        XCTAssertFalse(store.vaultFailure)
    }

    @MainActor func testWarmLockRetryRetainsFailureAndSeparateStopNotice() async throws {
        var clock = Date()
        let snapshot = try fixture("snapshot")
        let script = Script([.success(snapshot), .failure(.offline), .success(snapshot),
                             .failure(.insecure), .success(snapshot)])
        let store = Workspace(vault: MemoryVault(), transport: script, now: { clock })
        store.setRecoveryActive(true)
        await store.wake()
        clock.addTimeInterval(121)
        await store.refresh()
        XCTAssertTrue(store.locked && store.accessChecked)
        XCTAssertEqual(store.notice, Failure.offline.message)
        let stale = try XCTUnwrap(store.recoveryRequest)
        store.setRecoveryActive(false)
        store.setRecoveryActive(true)
        await store.retryAccess(stale)
        XCTAssertEqual(script.requests.count, 2)
        store.notice = "Stop unconfirmed"
        await store.retryAccess(try XCTUnwrap(store.recoveryRequest))
        XCTAssertTrue(store.writable)
        XCTAssertEqual(store.notice, "Stop unconfirmed")
        await store.refresh()
        XCTAssertTrue(store.locked)
        XCTAssertEqual(store.notice, Failure.insecure.message)
        await store.retryAccess(try XCTUnwrap(store.recoveryRequest))
        XCTAssertTrue(store.writable)
        XCTAssertNil(store.notice)
        XCTAssertEqual(script.requests.count, 5)
    }

    @MainActor func testWhileLockedLateRetryCannotUndoResetSleepOrCancellation() async throws {
        for outcome in ["reset", "sleep", "cancel", "inactive"] {
            let transport = HeldSnapshot(failFirst: true)
            let vault = MemoryVault()
            let store = Workspace(vault: vault, transport: transport)
            store.setRecoveryActive(true)
            await store.wake()
            let request = try XCTUnwrap(store.recoveryRequest)
            let retry = Task { await store.retryAccess(request) }
            await fulfillment(of: [transport.started], timeout: 3)
            XCTAssertTrue(store.refreshing && store.locked && store.accessChecked)
            XCTAssertEqual(store.notice, Failure.offline.message)
            switch outcome {
            case "reset": store.reset("Removed")
            case "sleep": store.sleep()
            case "inactive": store.setRecoveryActive(false)
            default:
                store.notice = nil
                retry.cancel()
            }
            await transport.finish(try fixture("snapshot"))
            await retry.value
            await store.retryAccess(request)
            XCTAssertNil(store.inbox)
            XCTAssertFalse(store.refreshing)
            XCTAssertEqual(store.locked, outcome != "reset")
            if outcome == "reset" {
                XCTAssertNil(vault.state)
                XCTAssertEqual(store.notice, "Removed")
            } else if outcome == "cancel" {
                XCTAssertTrue(store.accessChecked)
                XCTAssertNil(store.notice)
                XCTAssertNotNil(store.recoveryRequest)
            } else {
                XCTAssertNil(store.recoveryRequest)
            }
        }
    }

    @MainActor func testWorkspaceAccessFaultsClearButRoomDenialAndOperationsRemain() async throws {
        let snapshot = try fixture("snapshot")
        for fault in [Failure.offline, .unknown, .insecure, .incompatible, .denied] {
            let script = Script([.success(snapshot), .failure(fault), .success(snapshot)])
            let store = Workspace(vault: MemoryVault(), transport: script)
            store.setRecoveryActive(true)
            await store.wake()
            await store.loadRoom("room_web")
            XCTAssertEqual(store.notice, fault.message)
            XCTAssertEqual(store.locked, fault == .insecure || fault == .incompatible)
            XCTAssertEqual(store.offline, fault == .offline || fault == .unknown)
            if store.locked { await store.retryAccess(try XCTUnwrap(store.recoveryRequest)) }
            else { await store.refresh() }
            XCTAssertTrue(store.writable)
            XCTAssertEqual(store.notice, fault == .denied ? fault.message : nil)
            XCTAssertEqual(store.deniedRooms.contains("room_web"), fault == .denied)
        }
        let script = Script([.success(snapshot), .failure(.offline), .success(snapshot)])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        await store.revoke()
        let feedback = try XCTUnwrap(store.notice)
        XCTAssertTrue(feedback.contains("Revocation unconfirmed"))
        await store.refresh()
        XCTAssertTrue(store.writable)
        XCTAssertEqual(store.notice, feedback)
        for message in ["Decision uncertain", "Stop unconfirmed", Failure.offline.message] {
            script.replies = [.failure(.offline), .success(snapshot)]
            await store.loadRoom("room_web")
            store.notice = message
            await store.refresh()
            XCTAssertEqual(store.notice, message)
        }
    }

    @MainActor func testWorkspaceCancelledColdReadsNeverEnableReset() async throws {
        let snapshot = try fixture("snapshot")
        for outcome in ["cancel", "reset", "background", "inactive"] {
            let transport = HeldSnapshot()
            let store = Workspace(vault: MemoryVault(), transport: transport)
            store.setRecoveryActive(true)
            let cold = Task { await store.wake() }
            await fulfillment(of: [transport.started], timeout: 3)
            XCTAssertTrue(store.refreshing)
            switch outcome {
            case "reset": store.reset("Removed")
            case "background": store.sleep()
            case "inactive": store.setRecoveryActive(false)
            default: cold.cancel()
            }
            await transport.finish(snapshot)
            await cold.value
            XCTAssertFalse(store.refreshing)
            XCTAssertNil(store.inbox)
            XCTAssertNil(store.recoveryRequest)
            XCTAssertFalse(store.accessChecked)
            XCTAssertEqual(store.locked, outcome != "reset")
            XCTAssertFalse(store.writable)
        }
    }

    @MainActor func testWorkspaceTransportCancellationThenLegitimatePoll() async throws {
        final class Interrupted: Transport {
            var calls = 0
            var reply = Data()
            func send(_ request: URLRequest) async throws -> Data {
                calls += 1
                switch calls {
                case 1: throw URLError(.cancelled)
                case 2: throw Failure.denied
                case 3: throw CancellationError()
                default: return reply
                }
            }
        }
        let transport = Interrupted()
        transport.reply = try fixture("snapshot")
        let store = Workspace(vault: MemoryVault(), transport: transport)
        store.setRecoveryActive(true)
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await store.wake()
        }
        await cancelled.value
        XCTAssertNil(store.local)
        await store.wake()
        XCTAssertEqual(transport.calls, 1)
        XCTAssertTrue(store.locked)
        XCTAssertFalse(store.accessChecked)
        XCTAssertNil(store.recoveryRequest)
        let poll = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await store.refresh()
        }
        await poll.value
        XCTAssertEqual(transport.calls, 1)
        XCTAssertFalse(store.accessChecked)
        XCTAssertNil(store.recoveryRequest)
        await store.refresh()
        XCTAssertEqual(store.notice, Failure.denied.message)
        await store.retryAccess(try XCTUnwrap(store.recoveryRequest))
        XCTAssertTrue(store.accessChecked && store.locked)
        XCTAssertFalse(store.refreshing)
        XCTAssertEqual(store.notice, Failure.denied.message)
        await store.retryAccess(try XCTUnwrap(store.recoveryRequest))
        XCTAssertTrue(store.writable)
        XCTAssertNil(store.notice)
        XCTAssertEqual(transport.calls, 4)
    }

    @MainActor func testWorkspaceExpiryChecksColdAndWarmJournalBeforeErasing() async throws {
        let snapshot = try fixture("snapshot")
        let stop = try Mutation("/proposal/v1/proposals/pr_one/stops", ["expected_revision": 4])
        for queued in [true, false] {
            for path in ["cold", "room", "poll", "unauthorized"] {
                let vault = MemoryVault()
                let expiry = try XCTUnwrap(vault.state?.connection.device.expiresAt.instant)
                var clock = expiry.addingTimeInterval(-30)
                if queued { vault.state?.stops = [PendingStop(goalId: "pr_one", revision: 4, command: stop)] }
                let script = Script([])
                let store = Workspace(vault: vault, transport: script, now: { clock })
                if path == "cold" {
                    clock = expiry
                    await store.wake()
                    XCTAssertTrue(script.requests.isEmpty)
                } else {
                    script.replies = [.success(snapshot)]
                    if queued { script.replies.append(.failure(.offline)) }
                    await store.wake()
                    XCTAssertEqual(store.pending.count, queued ? 1 : 0)
                    let before = script.requests.count
                    if queued {
                        XCTAssertFalse(store.busy)
                        await store.revoke()
                        XCTAssertEqual(script.requests.count, before)
                        XCTAssertEqual(store.pending.first?.command.id, stop.id)
                        XCTAssertNotNil(vault.state)
                        XCTAssertEqual(vault.state?.stops.count, 1)
                        XCTAssertEqual(vault.state?.stops.first?.command.id, stop.id)
                        XCTAssertFalse(store.busy)
                    }
                    if path != "unauthorized" { clock = expiry }
                    switch path {
                    case "room":
                        script.replies = [.failure(.offline)]
                        await store.loadRoom("room_web")
                    case "unauthorized":
                        script.replies = [.failure(.unauthorized)]
                        await store.refresh()
                    default: await store.refresh()
                    }
                    XCTAssertEqual(script.requests.count, before + (path == "poll" ? 0 : 1))
                }
                let message = try XCTUnwrap(store.notice)
                XCTAssertEqual(message.contains("Stop may not have arrived"), queued)
                XCTAssertEqual(message.contains("Check Work on desktop"), queued)
                if !queued { XCTAssertEqual(message, Failure.unauthorized.message) }
                XCTAssertNil(vault.state)
                XCTAssertNil(store.local)
                XCTAssertNil(store.inbox)
                XCTAssertTrue(store.rooms.isEmpty && store.pending.isEmpty)
                XCTAssertFalse(store.writable)
                await store.refresh()
                XCTAssertEqual(script.requests.filter { $0.httpMethod == "POST" }.count, queued && path != "cold" ? 1 : 0)
            }
        }
    }

    #if canImport(UIKit)
    @MainActor func testWorkspaceVisualSymbolsResolve() {
        XCTAssertNotNil(UIImage(systemName: "lock.shield"))
        XCTAssertNotNil(UIImage(systemName: "lock.shield.fill"))
        for symbol in ["tray.full", "door.left.hand.open", "checklist", "lock.fill", "person.2.fill", "stop.fill",
                       "arrow.clockwise", "lock", "clock", "exclamationmark.triangle", "gearshape", "checkmark",
                       "wifi.slash", "xmark", "chevron.right", "note.text", "checkmark.circle.fill", "circle",
                       "checkmark.shield", "chevron.left.forwardslash.chevron.right", "info.circle", "person.fill",
                       "person.2", "plus"] {
            XCTAssertNotNil(UIImage(systemName: symbol), symbol)
        }
    }
    #endif
}

private actor HeldSnapshot: Transport {
    nonisolated let started = XCTestExpectation(description: "Snapshot requested")
    private var pending: CheckedContinuation<Data, Never>?
    private var failFirst: Bool
    private var requested = false

    init(failFirst: Bool = false) { self.failFirst = failFirst }

    func send(_ request: URLRequest) async throws -> Data {
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.path, "/local/v1/private/snapshot")
        if failFirst { failFirst = false; throw Failure.offline }
        guard !requested else { XCTFail("Duplicate retry"); throw Failure.offline }
        requested = true
        return await withCheckedContinuation { continuation in
            pending = continuation
            started.fulfill()
        }
    }

    func finish(_ data: Data) {
        pending?.resume(returning: data)
        pending = nil
    }
}
