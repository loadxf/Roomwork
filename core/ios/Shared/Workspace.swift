import Foundation
import Observation

struct PendingStop: Codable, Identifiable {
    let goalId: String
    let revision: Int
    let command: Mutation
    var proposal: Bool { command.path.hasPrefix("/proposal/v1/") }
    var id: String { proposal ? "proposal/" + goalId : goalId }
}

struct PendingDecision: Codable {
    let intakeId: String
    let expiresAt: String
    let command: Mutation
}

struct LocalState: Codable {
    let connection: Connection
    var drafts: [String: String] = [:]
    var pending: Mutation?
    var stops: [PendingStop] = []
    var decision: PendingDecision?
}

protocol Vault {
    func load() throws -> LocalState?
    func save(_ state: LocalState) throws
    func clear() throws
}

@MainActor @Observable
final class Workspace {
    private let transport: Transport
    private let vault: Vault
    private(set) var local: LocalState?
    private(set) var inbox: Inbox?
    private(set) var rooms: [String: Conversation] = [:]
    private(set) var proposals: [Proposal] = []
    private(set) var capabilities: ProposalCapabilities?
    private(set) var proposalIssue: String?
    private var proposalRead = UUID()
    private(set) var lastSync: Date?
    private(set) var offline = false
    private(set) var busy = false
    private(set) var refreshing = false
    private(set) var locked = true
    private(set) var vaultFailure = false
    private var generation = UUID()
    private var refreshSerial = 0
    private var sendingStops: Set<String> = []
    var notice: String?

    init(vault: Vault, transport: Transport) {
        self.vault = vault
        self.transport = transport
    }

    private var service: Service? { local.map { Service(transport: transport, connection: $0.connection) } }
    var writable: Bool { inbox?.localOnly == true && !locked && !offline && !busy && local?.pending == nil }
    var pending: [PendingStop] { local?.stops ?? [] }

    func sleep() {
        generation = UUID()
        locked = true
        inbox = nil
        rooms = [:]
        clearProposals()
        roomRequests = [:]
        lastIntake = nil
        local = nil
        lastSync = nil
        notice = nil
        refreshing = false
        busy = false
        sendingStops = []
    }

    func wake() async {
        sleep()
        vaultFailure = false
        do {
            local = try vault.load()
            guard let device = local?.connection.device else { locked = false; return }
            guard let expiry = device.expiresAt.instant, expiry > Date() else { reset(Failure.unauthorized.message); return }
            await refresh()
        } catch { storageFailed() }
    }

    private func storageFailed() {
        sleep()
        vaultFailure = true
        notice = Failure.storage.message
    }

    func reset(_ message: String) {
        sleep()
        do {
            try vault.clear()
            vaultFailure = false
            locked = false
            notice = message
        } catch { storageFailed() }
    }

    private func persist(_ value: LocalState) throws {
        do {
            try vault.save(value)
            local = value
        } catch { throw Failure.storage }
    }

    func draft(_ key: String) -> String { local?.drafts[key] ?? "" }

    func edit(_ key: String, text: String) {
        guard var state = local, state.pending?.draft != key, !locked else { return }
        if text.isEmpty { state.drafts.removeValue(forKey: key) } else { state.drafts[key] = text }
        do { try persist(state) }
        catch {
            local = state
            notice = "Draft is only in memory. Unlock the phone or free space before leaving."
        }
    }

    func pair(origin: String, code: String) async {
        guard local == nil, !busy, !vaultFailure else { return }
        let session = generation
        busy = true
        defer { if session == generation { busy = false } }
        do {
            let connection = try await Service.pair(origin: origin, code: code, transport: transport)
            guard generation == session else { return }
            try persist(LocalState(connection: connection))
            locked = true
            notice = nil
            await refresh()
        } catch {
            guard generation == session else { return }
            let fault = error as? Failure ?? .unknown
            notice = fault.message + " Check paired devices on desktop and use a fresh phone code."
        }
    }

    private func fail(_ error: Error) {
        let fault = error as? Failure ?? .unknown
        switch fault {
        case .unauthorized:
            reset("Access ended. A pending Stop may not have arrived. Check Work on desktop before pairing again.")
        case .incompatible, .insecure, .denied:
            locked = true
            clearProposals()
            inbox = nil
            rooms = [:]
            notice = fault.message
        case .offline, .unknown:
            offline = true
            notice = fault.message
        default: notice = fault.message
        }
    }

    func refresh() async {
        guard let service, !refreshing else { return }
        let session = generation
        refreshSerial += 1
        let serial = refreshSerial
        refreshing = true
        defer { if session == generation && serial == refreshSerial { refreshing = false } }
        do {
            let data: Inbox = try await service.get("/private/snapshot")
            guard session == generation, serial == refreshSerial else { return }
            try data.validate(device: service.connection.device)
            guard let expiry = service.connection.device.expiresAt.instant, expiry > Date() else {
                throw Failure.unauthorized
            }
            if var state = local, let decision = state.decision,
               data.intakes.contains(where: { $0.id == decision.intakeId && $0.route == "released" }) ||
                (decision.expiresAt.instant ?? .distantFuture) <= Date() {
                state.decision = nil
                try persist(state)
            }
            rooms = rooms.filter { _, snapshot in data.rooms.contains(snapshot.room) }
            lastSync = Date()
            inbox = data
            locked = false
            if offline || notice == Failure.incompatible.message || notice == Failure.denied.message { notice = nil }
            offline = false
            await deliverStops()
        } catch {
            guard session == generation, serial == refreshSerial else { return }
            fail(error)
            if let lastSync, Date().timeIntervalSince(lastSync) > 120 || (service.connection.device.expiresAt.instant ?? .distantPast) <= Date() {
                locked = true
                clearProposals()
                inbox = nil
                rooms = [:]
            }
        }
    }

    private func invalidateRead() {
        refreshSerial += 1
        refreshing = false
    }

    private var roomRequests: [String: UUID] = [:]

    func loadRoom(_ id: String) async {
        guard let service, let room = inbox?.rooms.first(where: { $0.id == id }), room.project || room.personal else { return }
        let session = generation
        let request = UUID()
        roomRequests[id] = request
        do {
            let data: Conversation = try await service.get("/rooms/\(id)/snapshot")
            guard session == generation, roomRequests[id] == request, inbox?.rooms.contains(room) == true else { return }
            try data.validate(for: room)
            rooms[id] = data
        } catch {
            guard session == generation, roomRequests[id] == request else { return }
            rooms.removeValue(forKey: id)
            fail(error)
        }
    }

    func proof(_ goal: Objective) async -> Receipt? {
        guard let service, let receiptId = goal.receiptId, !locked, !offline else { return nil }
        let session = generation
        do {
            let receipt: Receipt = try await service.get("\(goal.path)/receipts/\(receiptId)")
            guard session == generation, !locked else { return nil }
            try receipt.validate(for: goal)
            return receipt
        } catch {
            if session == generation { fail(error) }
            return nil
        }
    }

    // Persist one immutable command before transmission. Only Stop is sent again automatically.
    @discardableResult
    func commit(_ build: () throws -> Mutation) async -> Bool {
        guard writable, var state = local else { return false }
        do {
            let command = try build()
            guard !command.path.hasPrefix("/proposal/") else { throw Failure.input }
            state.pending = command
            try persist(state)
            return await resumeCommand()
        } catch { fail(error); return false }
    }

    var lastIntake: String?

    @discardableResult
    func resumeCommand() async -> Bool {
        guard let command = local?.pending, let service, inbox?.localOnly == true, !offline, !locked, !busy else { return false }
        busy = true
        let session = generation
        defer { if generation == session { busy = false } }
        do {
            let path = command.path
            var intakeId: String?
            if path == "/private/intakes" {
                let intake: Intake = try await service.post(command)
                intakeId = intake.id
            } else if path.hasPrefix("/private/items") {
                let _: Item = try await service.post(command)
            } else if path == "/rooms" {
                let _: Room = try await service.post(command)
            } else if path.hasSuffix("/notes") {
                let _: Note = try await service.post(command)
            } else if path.hasSuffix("/retry") {
                let _: Objective = try await service.post(command)
            } else { throw Failure.incompatible }
            guard session == generation, var current = local else { return false }
            current.pending = nil
            if let key = command.draft { current.drafts.removeValue(forKey: key) }
            try persist(current)
            lastIntake = intakeId
            notice = nil
            invalidateRead()
            await refresh()
            if path.hasSuffix("/notes") || path.hasSuffix("/retry"),
               let id = path.split(separator: "/").dropFirst().first, session == generation {
                await loadRoom(String(id))
            }
            return session == generation
        } catch {
            guard session == generation else { return false }
            if let fault = error as? Failure, [.stale, .policy, .runner, .denied].contains(fault), var current = local {
                current.pending = nil
                do { try persist(current) } catch { fail(error); return false }
            }
            fail(error)
            return false
        }
    }

    func preview(_ intake: Intake, room: Room, selected: Set<Int>) async -> Preview? {
        guard writable, let service, local?.decision == nil, room.project, inbox?.rooms.contains(room) == true else { return nil }
        let session = generation
        busy = true
        defer { if generation == session { busy = false } }
        do {
            let spans = try intake.selection(selected)
            let input = ReleaseInput(intakeRevision: intake.revision, roomId: room.id, spans: spans)
            let command = try Mutation("/private/intakes/\(intake.id)/previews", input)
            let response: Preview = try await service.post(command)
            guard generation == session, inbox?.rooms.contains(room) == true else { return nil }
            try response.validate(room: room, spans: spans)
            return response
        } catch {
            if generation == session { fail(error) }
            return nil
        }
    }

    func decide(_ preview: Preview, intake: Intake, room: Room, selected: Set<Int>, approve: Bool) async -> Bool {
        guard writable, let service, let inbox, var state = local, state.decision == nil, inbox.rooms.contains(room),
              inbox.intakes.contains(where: { $0.id == intake.id && $0.revision == intake.revision && $0.open }),
              !approve || inbox.runnerAvailable else { return false }
        let session = generation
        busy = true
        defer { if generation == session { busy = false } }
        do {
            try preview.validate(room: room, spans: intake.selection(selected))
            let verdict = Decision(verdict: approve ? "approve" : "deny", manifestDigest: preview.manifestDigest, nonce: preview.nonce)
            let path = "/private/intakes/\(intake.id)/previews/\(preview.grantId)/decision"
            let command = try Mutation(path, verdict)
            state.decision = PendingDecision(intakeId: intake.id, expiresAt: preview.expiresAt, command: command)
            try persist(state)
            let result: DecisionResult = try await service.post(command)
            guard generation == session else { return false }
            if approve {
                guard let goal = result.objective, goal.roomId == room.id,
                      goal.releasedText.utf8.elementsEqual(preview.manifest.releasedText.utf8),
                      goal.pmAdditions == preview.manifest.pmAdditions else { throw Failure.incompatible }
            } else if result.objective != nil { throw Failure.incompatible }
            if var current = local {
                current.decision = nil
                try persist(current)
            }
            invalidateRead()
            await refresh()
            if approve, generation == session { await loadRoom(room.id) }
            return generation == session
        } catch {
            guard generation == session else { return false }
            if let fault = error as? Failure, [.policy, .runner, .stale, .denied].contains(fault), var current = local {
                current.decision = nil
                do { try persist(current) } catch { fail(error); return false }
            }
            fail(error)
            if offline { notice = "Decision uncertain. Check the request in Private PM after reconnecting. Don’t send it again." }
            return false
        }
    }

    func stop(_ goal: Objective) async {
        guard goal.stoppable, var state = local, !locked, !pending.contains(where: { $0.id == goal.id }) else { return }
        do {
            let command = try Mutation(goal.path + "/stops", ["expected_revision": goal.revision])
            state.stops.append(PendingStop(goalId: goal.id, revision: goal.revision, command: command))
            try persist(state)
            await deliverStops()
        } catch { fail(error) }
    }

    private func deliverStops() async {
        guard let service, !locked else { return }
        let session = generation
        for entry in pending {
            guard session == generation, !locked else { return }
            guard !sendingStops.contains(entry.id), pending.contains(where: { $0.command.id == entry.command.id }) else { continue }
            sendingStops.insert(entry.id)
            defer { if generation == session { sendingStops.remove(entry.id) } }
            do {
                var roomId: String?
                if entry.proposal {
                    let proposal: Proposal = try await service.post(entry.command)
                    guard session == generation, !locked, proposal.id == entry.goalId, proposal.known,
                          proposal.stopState != "active", proposal.revision == entry.revision + 1,
                          entry.command.path == proposal.path + "/stops" else { throw Failure.incompatible }
                    proposalRead = UUID()
                    if let index = proposals.firstIndex(where: { $0.id == proposal.id }) { proposals[index] = proposal }
                } else {
                    let goal: Objective = try await service.post(entry.command)
                    guard goal.id == entry.id, goal.known, goal.stopState != "active", goal.revision > entry.revision,
                          entry.command.path == goal.path + "/stops" else { throw Failure.incompatible }
                    roomId = goal.roomId
                }
                guard session == generation, var state = local else { return }
                state.stops.removeAll { $0.command.id == entry.command.id }
                try persist(state)
                invalidateRead()
                await refresh()
                if let roomId, session == generation, rooms[roomId] != nil { await loadRoom(roomId) }
            } catch {
                guard generation == session else { return }
                if error as? Failure == .stale, var state = local {
                    state.stops.removeAll { $0.command.id == entry.command.id }
                    do { try persist(state) } catch { fail(error); return }
                    notice = "Stop wasn’t accepted for this revision. Check the current attempt and stop it separately if needed."
                } else { fail(error) }
            }
        }
    }

    func revoke() async {
        guard !busy, let service else { return }
        let session = generation
        busy = true
        defer { if generation == session { busy = false } }
        do {
            let path = "/devices/\(service.connection.device.deviceId)/revoke"
            let result: Revocation = try await service.post(Mutation(path, [String: String]()))
            guard session == generation else { return }
            guard result.revoked else { throw Failure.unknown }
            reset("This phone’s access was revoked.")
        } catch {
            guard session == generation else { return }
            fail(error)
            if offline || error as? Failure == .denied {
                notice = "Revocation unconfirmed. Check Devices on desktop. Local reset alone won’t revoke access."
            }
        }
    }
}

extension Objective {
    var path: String { "/rooms/\(roomId)/objectives/\(id)" }
}

extension Workspace {
    private func clearProposals() {
        proposalRead = UUID()
        proposals = []
        capabilities = nil
        proposalIssue = nil
    }

    var canPrepare: Bool {
        writable && capabilities?.manualAvailable == true && local?.decision == nil && proposalIssue == nil
    }

    func refreshProposals() async {
        guard let service, !offline, !locked, let inbox else { return }
        let read = UUID()
        proposalRead = read
        let session = generation
        do {
            let caps: ProposalCapabilities = try await service.get("/proposal/v1/capabilities")
            guard session == generation, read == proposalRead, !locked else { return }
            guard caps.phoneProfile else { throw Failure.incompatible }
            let result: ProposalList = try await service.get("/proposal/v1/proposals")
            guard session == generation, read == proposalRead, !locked else { return }
            guard Set(result.proposals.map(\.id)).count == result.proposals.count,
                  result.proposals.allSatisfy({ item in inbox.rooms.contains { $0.id == item.roomId && $0.project } })
            else { throw Failure.incompatible }
            capabilities = caps
            proposals = result.proposals.sorted { $0.updatedAt > $1.updatedAt }
            proposalIssue = nil
        } catch {
            guard session == generation, read == proposalRead, !Task.isCancelled else { return }
            let failure = error as? Failure ?? .unknown
            if failure == .unauthorized || failure == .insecure { fail(failure); return }
            if failure == .denied || failure == .incompatible { clearProposals() }
            proposalIssue = "Python proposals unavailable. Refresh or check proposal/1 on desktop."
        }
    }

    func manualPreview(_ input: ManualInput, room: Room) async -> ProposalPreview? {
        guard canPrepare, let service, inbox?.rooms.contains(room) == true,
              let intake = inbox?.intakes.first(where: { $0.id == input.intakeId }) else { return nil }
        busy = true
        let session = generation
        defer { if session == generation { busy = false } }
        do {
            try input.validate(against: intake, room: room)
            // Source and candidate exist only in memory. Never journal this request.
            let packet: ProposalPreview = try await service.post(Mutation("/proposal/v1/previews", input))
            guard session == generation, !locked, inbox?.rooms.contains(room) == true else { return nil }
            try packet.validate(input: input, room: room, deviceId: service.connection.device.deviceId)
            return packet
        } catch {
            if session == generation { proposalError(error) }
            return nil
        }
    }

    private func proposalError(_ error: Error) {
        let fault = error as? Failure ?? .unknown
        switch fault {
        case .incompatible, .denied:
            clearProposals()
            proposalIssue = "Proposal access changed. Refresh Work or check device access on desktop."
            notice = proposalIssue
        default: fail(fault)
        }
    }

    func decideManual(_ packet: ProposalPreview, input: ManualInput, room: Room, approve: Bool) async -> Bool {
        guard writable, !approve || canPrepare, let service, var state = local, state.decision == nil,
              inbox?.rooms.contains(room) == true,
              let intake = inbox?.intakes.first(where: { $0.id == input.intakeId }) else {
            notice = Failure.stale.message
            return false
        }
        busy = true
        let session = generation
        defer { if session == generation { busy = false } }
        do {
            try input.validate(against: intake, room: room)
            try packet.validate(input: input, room: room, deviceId: service.connection.device.deviceId)
            let verdict = Decision(verdict: approve ? "approve" : "deny", manifestDigest: packet.manifestDigest, nonce: packet.nonce)
            let command = try Mutation("/proposal/v1/previews/\(packet.grantId)/decision", verdict)
            state.decision = PendingDecision(intakeId: intake.id, expiresAt: packet.expiresAt, command: command)
            try persist(state)
            let result: ProposalDecision = try await service.post(command)
            guard session == generation, var current = local else { return false }
            if approve {
                guard let item = result.proposal, item.roomId == room.id, item.mode == "manual",
                      item.known else { throw Failure.incompatible }
            } else if result.proposal != nil { throw Failure.incompatible }
            current.decision = nil
            try persist(current)
            invalidateRead()
            await refresh()
            if session == generation { await refreshProposals() }
            if session == generation {
                notice = approve ? "Manual review accepted. Check Work for progress." : "Declined. No proposal started."
            }
            return generation == session
        } catch {
            guard session == generation else { return false }
            if let fault = error as? Failure, [.policy, .runner, .stale, .denied].contains(fault), var current = local {
                current.decision = nil
                do { try persist(current) } catch { fail(error); return false }
            }
            proposalError(error)
            if local?.decision != nil { notice = "Decision uncertain. Check Work after reconnecting. No automatic retry." }
            return false
        }
    }

    func current(_ item: Proposal) -> Bool {
        !locked && !offline && proposalIssue == nil && proposals.contains {
            $0.id == item.id && $0.roomId == item.roomId && $0.mode == item.mode && $0.revision == item.revision
                && $0.receiptId == item.receiptId && $0.state == item.state && $0.stopState == item.stopState
                && $0.billingState == item.billingState && $0.providerState == item.providerState
        }
    }

    func inspect(_ item: Proposal) async -> ProposalDetail? {
        guard current(item), item.known, let service, let room = inbox?.rooms.first(where: { $0.id == item.roomId })
        else { return nil }
        let session = generation
        do {
            let manifest: ProposalManifest = try await service.get(item.path + "/manifest")
            guard session == generation, current(item) else { return nil }
            try manifest.validate(room: room, deviceId: service.connection.device.deviceId)
            guard manifest.mode == item.mode else { throw Failure.proof }
            var proof: ProposalReceipt?
            if let id = item.receiptId {
                let record: ProposalReceipt = try await service.get(item.path + "/receipts/" + id)
                guard session == generation, current(item) else { return nil }
                try record.validate(for: item, manifest: manifest)
                proof = record
            }
            return ProposalDetail(manifest: manifest, receipt: proof)
        } catch {
            if session == generation && !Task.isCancelled { proposalError(error) }
            return nil
        }
    }

    func exportPatch(_ item: Proposal, detail: ProposalDetail) async -> Data? {
        guard current(item), item.state == "checked", let service, let receipt = detail.receipt else { return nil }
        let session = generation
        do {
            try receipt.validate(for: item, manifest: detail.manifest)
            let path = item.path + "/receipts/" + receipt.receiptId + "/patch"
            let request = try Endpoint(service.connection.origin).request(path, token: service.connection.device.token, mutation: nil)
            let bytes = try await transport.send(request)
            guard session == generation, current(item), bytes == Data(receipt.diff.utf8),
                  bytes.fingerprint == receipt.diffDigest else { throw Failure.proof }
            return bytes
        } catch {
            if session == generation { proposalError(error) }
            return nil
        }
    }

    func stopProposal(_ item: Proposal) async {
        guard item.stoppable, var state = local, !locked, !pending.contains(where: { $0.id == "proposal/" + item.id }),
              proposals.contains(where: { $0.id == item.id && $0.revision == item.revision && $0.stoppable }) else { return }
        do {
            let command = try Mutation(item.path + "/stops", ["expected_revision": item.revision])
            state.stops.append(PendingStop(goalId: item.id, revision: item.revision, command: command))
            try persist(state)
            if !offline { await deliverStops() }
        } catch { fail(error) }
    }
}
