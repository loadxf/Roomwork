import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import Roomwork

final class MemoryVault: Vault {
    var state: LocalState?
    var failWrites = false
    init() {
        state = LocalState(connection: Connection(origin: "https://studio.local:8766",
            device: Device(token: UUID().uuidString, deviceId: "dev_abc", expiresAt: "2099-01-01T00:00:00Z", admin: false)))
    }
    func load() -> LocalState? { state }
    func save(_ state: LocalState) throws {
        if failWrites { throw Failure.storage }
        self.state = state
    }
    func clear() { state = nil }
}

final class Script: Transport {
    var requests: [URLRequest] = []
    var replies: [Result<Data, Failure>]
    init(_ replies: [Result<Data, Failure>]) { self.replies = replies }
    func send(_ request: URLRequest) async throws -> Data {
        requests.append(request)
        guard !replies.isEmpty else {
            XCTFail("Unexpected network request")
            throw Failure.unknown
        }
        return try replies.removeFirst().get()
    }
}

extension XCTestCase {
    func fixture(_ name: String) throws -> Data {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: Self.self)
        #endif
        return try Data(contentsOf: XCTUnwrap(bundle.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")))
    }

    func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }
}

final class ClientTests: XCTestCase {
    @MainActor func testUnavailableStarterDoesNotDisablePrivateCapture() async throws {
        let original = String(decoding: try fixture("snapshot"), as: UTF8.self)
        let unavailable = original.replacingOccurrences(of: "Local deterministic runner", with: "Local runner unavailable")
            .replacingOccurrences(of: "\"runner_available\": true", with: "\"runner_available\": false")
        let store = Workspace(vault: MemoryVault(), transport: Script([.success(Data(unavailable.utf8))]))
        await store.wake()
        XCTAssertEqual(store.inbox?.runnerAvailable, false)
        XCTAssertTrue(store.writable)
    }

    func testOriginAndRequestBoundary() throws {
        for address in ["http://127.0.0.1:8765", "https://host", "https://host:8766/", "https://a@host:8766",
                        "https://host:8766?a", "https://host:8766#x", "https://host:8766/local/v1", "https://host%2f:8766"] {
            XCTAssertThrowsError(try Endpoint(address))
        }
        let endpoint = try Endpoint("https://studio.local:8766")
        let id = UUID().uuidString
        XCTAssertThrowsError(try endpoint.request("/private/snapshot", token: nil, mutation: nil))
        XCTAssertThrowsError(try endpoint.request("/rooms/../snapshot", token: id, mutation: nil))
        XCTAssertThrowsError(try endpoint.request("/pair", token: id, mutation: nil))
        let request = try endpoint.request("/private/snapshot", token: id, mutation: nil)
        XCTAssertEqual(request.url?.absoluteString, "https://studio.local:8766/local/v1/private/snapshot")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + id)
        XCTAssertNil(request.httpBody)
    }

    func testEndpointRequiresExactBracketedIPv6WithoutScopeOrDowngrade() throws {
        for host in ["[::1]", "[2001:db8::1]", "[FD00:0:0:0:0:0:0:1]", "studio.local", "192.168.1.42"] {
            let origin = "https://\(host):8766"
            let endpoint = try Endpoint(origin)
            let request = try endpoint.request("/pair", token: nil, mutation: nil)
            XCTAssertEqual(request.url?.absoluteString, origin + "/local/v1/pair")
        }
        for host in ["[::::]", "[abcd]", "[1:2:3]", "[::1::2]", "[abcde::1]", "[::ffff:127.0.0.1]",
                     "2001:db8::1", "[]", "[fe80::1%25en0]", "[fe80::1%en0]", "[::1]@other", "user@[::1]"] {
            XCTAssertThrowsError(try Endpoint("https://\(host):8766"), host)
        }
        for origin in ["http://[::1]:8766", "https://[::1]:8765", "https://[::1]:8766/", "https://[::1]:8766?x"] {
            XCTAssertThrowsError(try Endpoint(origin))
        }
    }

    func testPairingIsOneUseAndRejectsAdmin() async throws {
        let transport = Script([.success(try fixture("admin"))])
        let challenge = UUID().uuidString
        do {
            _ = try await Service.pair(origin: "https://studio.local:8766", code: challenge, transport: transport)
            XCTFail("Admin enrollment must be refused")
        } catch { XCTAssertEqual(error as? Failure, .admin) }
        XCTAssertEqual(transport.requests.count, 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.url?.path, "/local/v1/pair")
        XCTAssertEqual(try body(request)["code"] as? String, challenge)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Idempotency-Key"))
    }

    func testSourceSpansRequireBytesAndOrder() throws {
        let data: Inbox = try Service.decode(fixture("snapshot"))
        let item = try XCTUnwrap(data.intakes.last)
        let first = try XCTUnwrap(item.spans.first)
        XCTAssertTrue(first.quote.contains("雪"))
        XCTAssertThrowsError(try item.selection([]))
        XCTAssertThrowsError(try item.selection([1]))
        let result = try item.selection(Set(item.spans.reversed().map(\.id)))
        XCTAssertEqual(result, item.spans)
        XCTAssertEqual(try item.selection([first.id]).map(\.quote), [first.quote])
        let changed = try String(decoding: fixture("snapshot"), as: UTF8.self)
            .replacingOccurrences(of: "雪", with: "a")
        let invalid: Inbox = try Service.decode(Data(changed.utf8))
        XCTAssertThrowsError(try invalid.intakes.last?.selection([0]))
    }

    func testManifestRejectsChangedAudienceExtraBytesAndExpiry() throws {
        let data: Inbox = try Service.decode(fixture("snapshot"))
        let item = try XCTUnwrap(data.intakes.first)
        let room = try XCTUnwrap(data.rooms.first)
        let spans = try item.selection([0, item.spans[1].id])
        let preview: Roomwork.Preview = try Service.decode(fixture("preview"))
        XCTAssertNoThrow(try preview.validate(room: room, spans: spans))
        XCTAssertThrowsError(try preview.validate(room: room, spans: spans, now: Date.distantFuture))
        XCTAssertThrowsError(try preview.validate(room: data.rooms[1], spans: spans))
        XCTAssertThrowsError(try preview.validate(room: room, spans: [spans[0]]))
        for (target, value) in [("audience_epoch", 2 as Any), ("provider", "external" as Any),
                                ("released_text", "Extra text" as Any)] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("preview")) as? [String: Any])
            var manifest = try XCTUnwrap(object["manifest"] as? [String: Any])
            manifest[target] = value
            object["manifest"] = manifest
            let altered: Roomwork.Preview = try Service.decode(JSONSerialization.data(withJSONObject: object))
            XCTAssertThrowsError(try altered.validate(room: room, spans: spans))
        }
    }

    @MainActor func testUnicodeJSONRequestKeepsFullSpanOffsetsAndChoosesOtherRoom() async throws {
        let start = try fixture("snapshot")
        let data: Inbox = try Service.decode(start)
        let intake = data.intakes[1]
        let room = data.rooms[1]
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("preview")) as? [String: Any])
        var manifest = try XCTUnwrap(record["manifest"] as? [String: Any])
        manifest["room_id"] = room.id
        manifest["room_name"] = room.name
        manifest["released_text"] = intake.text
        record["manifest"] = manifest
        let script = Script([.success(start), .success(try JSONSerialization.data(withJSONObject: record))])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        let packet = await store.preview(intake, room: room, selected: Set(intake.spans.map(\.id)))
        XCTAssertEqual(packet?.manifest.releasedText, "Export 雪 as Unicode in JSON.\nNo push.")
        let request = try body(script.requests[1])
        let spans = try XCTUnwrap(request["spans"] as? [[String: Any]])
        XCTAssertEqual(spans[1]["start_utf8"] as? Int, "Export 雪 as Unicode in JSON.\n".utf8.count)
        XCTAssertEqual(request["room_id"] as? String, "room_ios")
        XCTAssertEqual(script.requests.count, 2)
    }

    @MainActor func testProjectNamesAndChecklistRevisionAreClosedInputs() async throws {
        let start = try fixture("snapshot")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: start) as? [String: Any])
        let room = try XCTUnwrap(object["rooms"] as? [[String: Any]])[0]
        let script = Script([.success(start), .success(try JSONSerialization.data(withJSONObject: room)),
                             .success(start), .failure(.stale)])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        await store.commit { try Mutation("/rooms", NewRoom(name: "Atlas Web", coderName: "Ari", checkerName: "Lee")) }
        XCTAssertEqual(try body(script.requests[1]) as? [String: String],
                       ["name": "Atlas Web", "coder_name": "Ari", "checker_name": "Lee"])
        await store.commit { try Mutation("/private/items/itm_abc", ItemUpdate(done: true, expectedRevision: 7)) }
        let update = try body(script.requests[3])
        XCTAssertEqual(update["expected_revision"] as? Int, 7)
        XCTAssertEqual(update["done"] as? Bool, true)
        XCTAssertEqual(store.notice, Failure.stale.message)
        XCTAssertNil(store.local?.pending)
    }

    @MainActor func testDisambiguationAndExactDecision() async throws {
        let start = try fixture("snapshot")
        let script = Script([.success(start), .success(try fixture("preview")), .success(try fixture("decision")),
                             .success(try fixture("released")), .success(try fixture("room"))])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        let inbox = try XCTUnwrap(store.inbox)
        let item = try XCTUnwrap(inbox.intakes.first)
        XCTAssertEqual(item.route, "ambiguous")
        XCTAssertEqual(script.requests.count, 1)
        let selected: Set<Int> = [item.spans[1].id, 0]
        let room = inbox.rooms[0]
        let response = await store.preview(item, room: room, selected: selected)
        let packet = try XCTUnwrap(response)
        let preview = script.requests[1]
        XCTAssertEqual(preview.url?.path, "/local/v1/private/intakes/in_csv/previews")
        let spans = try XCTUnwrap(try body(preview)["spans"] as? [[String: Any]])
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans[1]["start_utf8"] as? Int, item.spans[1].id)
        XCTAssertEqual(spans[1]["quote"] as? String, "No import changes. No push.")
        XCTAssertFalse(String(decoding: try XCTUnwrap(preview.httpBody), as: UTF8.self).contains("private marker"))
        let approved = await store.decide(packet, intake: item, room: room, selected: selected, approve: true)
        XCTAssertTrue(approved)
        let decision = try body(script.requests[2])
        XCTAssertEqual(Set(decision.keys), ["manifest_digest","nonce","verdict"])
        XCTAssertEqual(decision["nonce"] as? String, packet.nonce)
        XCTAssertEqual(decision["verdict"] as? String, "approve")
        XCTAssertEqual(store.inbox?.intakes.first?.route, "released")
        XCTAssertEqual(store.rooms[room.id]?.objectives.first?.releasedText, packet.manifest.releasedText)
        XCTAssertTrue(script.replies.isEmpty)
    }

    @MainActor func testExpiredOrRevokedSessionHasNoContent() async throws {
        let vault = MemoryVault()
        let script = Script([.success(try fixture("snapshot")), .failure(.unauthorized)])
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        store.edit("request", text: "private marker")
        XCTAssertEqual(store.draft("note/room_web/1"), "")
        store.sleep()
        XCTAssertNil(store.inbox)
        XCTAssertEqual(store.draft("request"), "")
        await store.wake()
        XCTAssertNil(vault.state)
        XCTAssertNil(store.inbox)
        XCTAssertTrue(store.rooms.isEmpty)
        XCTAssertFalse(store.writable)
    }

    @MainActor func testLostDecisionSurvivesRestartWithoutReplayingRelease() async throws {
        let start = try fixture("snapshot")
        let script = Script([.success(start), .success(try fixture("preview")), .failure(.offline),
                             .success(start), .success(try fixture("released"))])
        let vault = MemoryVault()
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        let data = try XCTUnwrap(store.inbox)
        let item = data.intakes[0]
        let selected: Set<Int> = [0, item.spans[1].id]
        let response = await store.preview(item, room: data.rooms[0], selected: selected)
        let result = await store.decide(try XCTUnwrap(response), intake: item, room: data.rooms[0],
                                        selected: selected, approve: true)
        XCTAssertFalse(result)
        await store.wake()
        XCTAssertNotNil(vault.state?.decision)
        let second = await store.preview(item, room: data.rooms[0], selected: selected)
        XCTAssertNil(second)
        await store.refresh()
        XCTAssertNil(vault.state?.decision)
        XCTAssertEqual(script.requests.filter { $0.url?.path.hasSuffix("/decision") == true }.count, 1)
        XCTAssertEqual(store.inbox?.intakes.first?.route, "released")
    }

    @MainActor func testDeclineCannotScheduleAnObjective() async throws {
        let start = try fixture("snapshot")
        let script = Script([.success(start), .success(try fixture("preview")),
                             .success(Data(#"{"objective":null}"#.utf8)), .success(start)])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        let inbox = try XCTUnwrap(store.inbox)
        let item = inbox.intakes[0]
        let selected: Set<Int> = [0, item.spans[1].id]
        let result = await store.preview(item, room: inbox.rooms[0], selected: selected)
        let declined = await store.decide(try XCTUnwrap(result), intake: item, room: inbox.rooms[0],
                                          selected: selected, approve: false)
        XCTAssertTrue(declined)
        XCTAssertEqual(try body(script.requests[2])["verdict"] as? String, "deny")
        XCTAssertEqual(store.inbox?.objectives.count, 0)
        XCTAssertTrue(store.rooms.isEmpty)
    }

    @MainActor func testRoomNoteNeverUsesPrivateDraftAndCarriesAudienceEpoch() async throws {
        let start = try fixture("snapshot")
        let response = Data(#"{"note_id":"note_1","text":"Check later","created_at":"2027-01-01T00:00:00Z"}"#.utf8)
        let script = Script([.success(start), .success(response), .success(start), .success(try fixture("room"))])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        let key = "note/room_web/1"
        store.edit("request", text: "private marker")
        store.edit(key, text: "Check later")
        let note = NoteInput(text: store.draft(key), audienceEpoch: 1)
        await store.commit { try Mutation("/rooms/room_web/notes", note, draft: key) }
        let request = script.requests[1]
        XCTAssertEqual(request.url?.path, "/local/v1/rooms/room_web/notes")
        XCTAssertEqual(try body(request)["text"] as? String, "Check later")
        XCTAssertEqual(try body(request)["audience_epoch"] as? Int, 1)
        XCTAssertEqual(store.draft("request"), "private marker")
        XCTAssertEqual(store.draft(key), "")
    }

    @MainActor func testRevokeRequiresServiceAcknowledgmentAndResetIsLocalOnly() async throws {
        let vault = MemoryVault()
        let script = Script([.success(try fixture("snapshot")), .failure(.offline),
                             .success(Data(#"{"revoked":true}"#.utf8))])
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        await store.revoke()
        XCTAssertNotNil(vault.state)
        XCTAssertEqual(script.requests[1].url?.path, "/local/v1/devices/dev_abc/revoke")
        await store.revoke()
        XCTAssertNil(vault.state)
        XCTAssertNil(store.inbox)
        store.reset("Local reset")
        XCTAssertEqual(script.requests.count, 3)
    }

    @MainActor func testStaleStopDoesNotFollowNewRevision() async throws {
        let script = Script([.success(try fixture("released")), .failure(.stale), .success(try fixture("uncertain"))])
        let store = Workspace(vault: MemoryVault(), transport: script)
        await store.wake()
        let goal = try XCTUnwrap(store.inbox?.objectives.first)
        await store.stop(goal)
        XCTAssertTrue(store.pending.isEmpty)
        XCTAssertTrue(store.notice?.contains("revision") == true)
        await store.refresh()
        XCTAssertEqual(script.requests.filter { $0.httpMethod == "POST" }.count, 1)
        XCTAssertEqual(store.inbox?.objectives.first?.revision, 2)
    }

    @MainActor func testLostReplyPreservesDraftAndUsesOriginalKeyOnExplicitRetry() async throws {
        let vault = MemoryVault()
        let start = try fixture("snapshot")
        let script = Script([.success(start), .failure(.offline), .success(start),
                             .success(try fixture("item")), .success(start)])
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        store.edit("checklist", text: "Inspect settings")
        await store.commit { try Mutation("/private/items", ["text": "Inspect settings"], draft: "checklist") }
        XCTAssertNotNil(vault.state?.pending)
        await store.wake()
        XCTAssertEqual(store.draft("checklist"), "Inspect settings")
        XCTAssertFalse(store.writable)
        XCTAssertEqual(script.requests.count, 3)
        await store.resumeCommand()
        XCTAssertEqual(script.requests[1].httpBody, script.requests[3].httpBody)
        XCTAssertEqual(script.requests[1].value(forHTTPHeaderField: "Idempotency-Key"),
                       script.requests[3].value(forHTTPHeaderField: "Idempotency-Key"))
        XCTAssertEqual(store.draft("checklist"), "")
        XCTAssertTrue(store.writable)
    }

    @MainActor func testStopAfterDisconnectAndColdStartRetainsFenceUntilConfirmed() async throws {
        let vault = MemoryVault()
        let start = try fixture("released")
        let script = Script([.success(start), .failure(.offline), .success(start),
                             .success(try fixture("stopping")), .success(try fixture("uncertain"))])
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        let goal = try XCTUnwrap(store.inbox?.objectives.first)
        await store.stop(goal)
        XCTAssertEqual(vault.state?.stops.count, 1)
        XCTAssertTrue(store.offline)
        await store.wake()
        XCTAssertEqual(script.requests[1].httpBody, script.requests[3].httpBody)
        XCTAssertEqual(try body(script.requests[3])["expected_revision"] as? Int, 1)
        XCTAssertEqual(script.requests[1].value(forHTTPHeaderField: "Idempotency-Key"),
                       script.requests[3].value(forHTTPHeaderField: "Idempotency-Key"))
        XCTAssertTrue(store.pending.isEmpty)
        let uncertain = try XCTUnwrap(store.inbox?.objectives.first)
        XCTAssertFalse(uncertain.retryable)
        XCTAssertTrue(uncertain.needsAttention)
        XCTAssertEqual(uncertain.stopState, "unconfirmed")
    }

    @MainActor func testStorageFailureBlocksMutationAndRoomMismatchClearsProjection() async throws {
        let vault = MemoryVault()
        let script = Script([.success(try fixture("snapshot")), .success(try fixture("room"))])
        let store = Workspace(vault: vault, transport: script)
        await store.wake()
        vault.failWrites = true
        await store.commit { try Mutation("/private/items", ["text": "An item"]) }
        XCTAssertEqual(script.requests.count, 1)
        await store.loadRoom("room_ios")
        XCTAssertTrue(store.locked)
        XCTAssertTrue(store.rooms.isEmpty)
        XCTAssertNil(store.inbox)
    }

    func testVerifiedRequiresSameCandidateRealCountsAndFailingBaseline() throws {
        let goal: Objective = try Service.decode(fixture("verified"))
        let valid: Receipt = try Service.decode(fixture("receipt"))
        XCTAssertNoThrow(try valid.validate(for: goal))
        for (key, value) in [("candidate_digest", "other" as Any), ("passed", 0 as Any),
                             ("baseline", "pass" as Any), ("result", "skipped" as Any), ("evidence", "" as Any)] {
            var data = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("receipt")) as? [String: Any])
            var checks = try XCTUnwrap(data["checks"] as? [[String: Any]])
            checks[0][key] = value
            data["checks"] = checks
            let bad: Receipt = try Service.decode(JSONSerialization.data(withJSONObject: data))
            XCTAssertThrowsError(try bad.validate(for: goal))
        }
    }
}
