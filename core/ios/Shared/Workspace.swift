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
}

struct RejectedStop: Codable, Identifiable {
    let id: String
    let revision: Int
}

struct ApprovalBinding: Codable {
    let digest, device, origin: String

    init(_ digest: String, connection: Connection) {
        self.digest = digest
        device = connection.device.deviceId
        origin = Data(connection.origin.utf8).fingerprint
    }

    func matches(_ digest: String, connection: Connection) -> Bool {
        self.digest == digest && device == connection.device.deviceId
            && origin == Data(connection.origin.utf8).fingerprint
    }
}

struct LocalState: Codable {
    let connection: Connection
    var drafts: [String: String] = [:]
    var pending: Mutation?
    var stops: [PendingStop] = []
    var decision: PendingDecision?
    var rejectedStops: [RejectedStop]?
    var bindings: [String: ApprovalBinding]?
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
    private let now: () -> Date
    private(set) var local: LocalState?
    private(set) var inbox: Inbox?
    private(set) var rooms: [String: Conversation] = [:]
    private(set) var proposals: [Proposal] = []
    private(set) var capabilities: ProposalCapabilities?
    private(set) var proposalIssue: String?
    private(set) var capabilityIssue: String?
    private(set) var reconciledCommand: String?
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
    private(set) var deniedRooms: Set<String> = []
    private(set) var accessChecked = false
    private var recoveryActive = false
    private var recoveryID = UUID()
    private var accessNotice = false
    var notice: String? {
        didSet { accessNotice = false }
    }

    init(vault: Vault, transport: Transport, now: @escaping () -> Date = Date.init) {
        self.now = now
        self.vault = vault
        self.transport = transport
    }

    private var service: Service? { local.map { Service(transport: transport, connection: $0.connection) } }
    var writable: Bool { inbox?.localOnly == true && !locked && !offline && !busy && local?.pending == nil }
    var pending: [PendingStop] { local?.stops ?? [] }

    // Bind both gestures to the visible, idle check. A queued gesture cannot start a later one.
    var recoveryRequest: UUID? {
        recoveryActive && locked && accessChecked && !refreshing && !busy ? recoveryID : nil
    }

    func setRecoveryActive(_ active: Bool) {
        recoveryActive = active
        recoveryID = UUID()
        if !active && locked && refreshing { invalidateRead() }
    }

    func retryAccess(_ request: UUID) async {
        guard !Task.isCancelled, request == recoveryRequest else { return }
        if vaultFailure || service == nil {
            await wake()
        } else {
            await refresh()
        }
    }

    func sleep() {
        recoveryID = UUID()
        accessChecked = false
        generation = UUID()
        locked = true
        inbox = nil
        rooms = [:]
        deniedRooms = []
        clearProposals()
        roomRequests = [:]
        lastIntake = nil
        reconciledCommand = nil
        local = nil
        lastSync = nil
        notice = nil
        refreshing = false
        busy = false
        sendingStops = []
    }

    func wake() async {
        guard !Task.isCancelled else { return }
        let recovering = locked && accessChecked
        let warning = notice
        let wasAccessNotice = accessNotice
        sleep()
        if recovering {
            accessChecked = true
            notice = warning
            accessNotice = wasAccessNotice
        }
        vaultFailure = false
        do {
            local = try vault.load()
            guard let device = local?.connection.device else {
                if accessNotice { notice = nil }
                locked = false
                return
            }
            guard let expiry = device.expiresAt.instant, expiry > now() else { endAccess(); return }
            await refresh()
        } catch {
            storageFailed()
            if error as? Failure == .orphanedCredential {
                notice = Failure.orphanedCredential.message
                accessNotice = true
            }
        }
    }

    private func storageFailed() {
        sleep()
        vaultFailure = true
        accessChecked = true
        notice = Failure.storage.message
        accessNotice = true
    }

    private func endAccess() {
        let message = pending.isEmpty ? Failure.unauthorized.message
            : "Access ended. A pending Stop may not have arrived. Check Work on desktop before pairing again."
        reset(message)
    }

    func reset(_ message: String) {
        sleep()
        do {
            try vault.clear()
            offline = false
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

    private func fail(_ error: Error, rootRead: Bool = false) {
        if cancelled(error) { return }
        let fault = error as? Failure ?? .unknown
        switch fault {
        case .unauthorized:
            endAccess()
        case .denied where !rootRead:
            notice = fault.message
        case .incompatible, .insecure, .denied:
            locked = true
            clearProposals()
            inbox = nil
            rooms = [:]
            notice = fault.message
            accessNotice = true
        case .offline, .unknown:
            offline = true
            notice = fault.message
            accessNotice = true
        default:
            notice = fault.message
            accessNotice = rootRead
        }
    }

    private func cancelled(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private func retainWarmSession() -> Bool {
        guard let expiry = local?.connection.device.expiresAt.instant, expiry > now() else {
            endAccess()
            return false
        }
        guard let lastSync, now().timeIntervalSince(lastSync) <= 120 else {
            locked = true
            clearProposals()
            inbox = nil
            rooms = [:]
            return false
        }
        return !locked
    }

    func refresh() async {
        guard let service, !refreshing else { return }
        guard !Task.isCancelled else { return }
        recoveryID = UUID()
        guard let expiry = service.connection.device.expiresAt.instant, expiry > now() else {
            endAccess()
            return
        }
        let session = generation
        if !locked { _ = retainWarmSession() }
        guard generation == session else { return }
        refreshSerial += 1
        let serial = refreshSerial
        refreshing = true
        defer {
            if session == generation && serial == refreshSerial {
                refreshing = false
            }
        }
        do {
            let data: Inbox = try await service.get("/private/snapshot")
            guard !Task.isCancelled, session == generation, serial == refreshSerial else { return }
            try data.validate(device: service.connection.device)
            guard let expiry = service.connection.device.expiresAt.instant, expiry > now() else {
                throw Failure.unauthorized
            }
            if var state = local, let decision = state.decision,
               data.intakes.contains(where: { $0.id == decision.intakeId && $0.route == "released" }) ||
                (decision.expiresAt.instant ?? .distantFuture) <= now() {
                state.decision = nil
                try persist(state)
            }
            rooms = rooms.filter { _, snapshot in data.rooms.contains(snapshot.room) }
            proposals.removeAll { item in !data.rooms.contains { $0.id == item.roomId && $0.project } }
            if let command = local?.pending {
                let needsRoom = data.rooms.contains { command.path == "/rooms/\($0.id)/notes" }
                if !needsRoom && !busy { reconciledCommand = command.id }
            } else { reconciledCommand = nil }
            accessChecked = true
            lastSync = now()
            inbox = data
            locked = false
            if accessNotice { notice = nil }
            offline = false
            await deliverStops()
        } catch {
            guard !Task.isCancelled, session == generation, serial == refreshSerial else { return }
            guard !cancelled(error) else { return }
            accessChecked = true
            fail(error, rootRead: true)
            if generation == session { _ = retainWarmSession() }
        }
    }

    private func invalidateRead() {
        recoveryID = UUID()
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
            deniedRooms.remove(id)
            rooms[id] = data
            if let command = local?.pending, command.path == "/rooms/\(id)/notes", !busy {
                reconciledCommand = command.id
            }
        } catch {
            guard session == generation, roomRequests[id] == request, !cancelled(error) else { return }
            if let failure = error as? Failure, [.denied, .incompatible, .insecure, .unauthorized].contains(failure) {
                rooms.removeValue(forKey: id)
            }
            if error as? Failure == .denied {
                deniedRooms.insert(id)
                notice = Failure.denied.message
                if let command = local?.pending, command.path == "/rooms/\(id)/notes", !busy {
                    reconciledCommand = command.id
                }
                return
            }
            fail(error)
            if generation == session { _ = retainWarmSession() }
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

    func sharingIssue(_ room: Room) -> String? {
        guard !deniedRooms.contains(room.id), inbox?.rooms.contains(room) == true else { return Failure.denied.message }
        return room.personal || room.clearAudience ? nil : Room.audienceWarning
    }

    private func noteAllowed(_ path: String) -> Bool {
        guard path.hasSuffix("/notes") else { return true }
        guard let room = inbox?.rooms.first(where: { path == "/rooms/\($0.id)/notes" }) else {
            notice = Failure.denied.message
            return false
        }
        if let issue = sharingIssue(room) { notice = issue; return false }
        return true
    }

    // Persist one immutable command before transmission. Only Stop is sent again automatically.
    @discardableResult
    func commit(_ build: () throws -> Mutation) async -> Bool {
        guard writable, var state = local else { return false }
        do {
            let command = try build()
            guard !command.path.hasPrefix("/proposal/") else { throw Failure.input }
            guard noteAllowed(command.path) else { return false }
            state.pending = command
            try persist(state)
            return await resumeCommand()
        } catch { fail(error); return false }
    }

    var lastIntake: String?

    func abandon(_ id: String) {
        guard !locked, !busy, !offline, var state = local, state.pending?.id == id,
              reconciledCommand == id else { return }
        state.pending = nil
        do {
            try persist(state)
            reconciledCommand = nil
            notice = "Retry removed. The service may have received the original request. Check activity before resending."
        } catch { fail(error) }
    }

    func acknowledgeStop(_ outcome: RejectedStop) {
        guard !locked, !offline, var state = local else { return }
        state.rejectedStops?.removeAll { $0.id == outcome.id && $0.revision == outcome.revision }
        do { try persist(state) } catch { fail(error) }
    }

    @discardableResult
    func resumeCommand() async -> Bool {
        guard let command = local?.pending, let service, inbox?.localOnly == true, !offline, !locked, !busy else { return false }
        guard noteAllowed(command.path) else { return false }
        reconciledCommand = nil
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
                if command.path == "/rooms", fault == .stale || fault == .policy {
                    notice = "Project not created. Check for an existing project name and choose distinct specialist names without outer spaces."
                    return false
                }
            }
            fail(error)
            return false
        }
    }

    func preview(_ intake: Intake, room: Room, selected: Set<Int>) async -> Preview? {
        if let issue = sharingIssue(room) { notice = issue; return nil }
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
        if approve, let issue = sharingIssue(room) { notice = issue; return false }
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
            if approve {
                state.decision = PendingDecision(intakeId: intake.id, expiresAt: preview.expiresAt)
                try persist(state)
            }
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
            if offline { notice = approve ? "Decision uncertain. Check the request in Private PM after reconnecting. Don’t send it again." : "Decline delivery uncertain. Nothing was approved here. Refresh before a new review." }
            return false
        }
    }

    func canStop(_ goal: Objective) -> Bool {
        guard !locked, goal.stoppable, !deniedRooms.contains(goal.roomId), let inbox,
              inbox.rooms.contains(where: { $0.project && $0.id == goal.roomId }) else { return false }
        let summary = inbox.objectives.first { $0.id == goal.id && $0.roomId == goal.roomId }
        var sources = [summary].compactMap { $0 }
        if let room = rooms[goal.roomId] {
            guard let entry = room.objectives.first(where: { $0.id == goal.id && $0.roomId == goal.roomId }) else {
                return false
            }
            sources.append(entry)
        }
        guard sources.contains(where: { $0.revision == goal.revision && $0.attempt == goal.attempt }) else { return false }
        return sources.allSatisfy {
            ($0.revision < goal.revision && $0.attempt <= goal.attempt)
                || ($0.revision == goal.revision && $0.attempt == goal.attempt && $0.stoppable)
        }
    }

    func stop(_ goal: Objective) async {
        guard goal.stoppable, var state = local, !locked, retainWarmSession(),
              canStop(goal),
              !pending.contains(where: { $0.id == goal.id }) else { return }
        do {
            let command = try Mutation(goal.path + "/stops", ["expected_revision": goal.revision])
            state.stops.append(PendingStop(goalId: goal.id, revision: goal.revision, command: command))
            try persist(state)
            if !offline { await deliverStops() }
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
                if let failure = error as? Failure, [.denied, .policy, .stale].contains(failure), var state = local {
                    if entry.proposal && failure == .denied { removeProposal(entry.goalId) }
                    state.stops.removeAll { $0.command.id == entry.command.id }
                    var outcomes = state.rejectedStops ?? []
                    outcomes.removeAll { $0.id == entry.id }
                    outcomes.append(RejectedStop(id: entry.id, revision: entry.revision))
                    state.rejectedStops = outcomes
                    do { try persist(state) } catch { fail(error); return }
                    notice = "Stop not accepted for this revision. Work may continue. Refresh Work and check this attempt."
                } else { fail(error) }
            }
        }
    }

    func revoke() async {
        guard !busy, pending.isEmpty, let service else { return }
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
            if error as? Failure != .denied { fail(error) }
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
    private func removeProposal(_ id: String) {
        proposalRead = UUID()
        proposals.removeAll { $0.id == id }
    }

    private func clearProposals() {
        proposalRead = UUID()
        proposals = []
        capabilities = nil
        capabilityIssue = nil
        proposalIssue = nil
    }

    var canPrepare: Bool {
        writable && capabilities?.manualAvailable == true && local?.decision == nil && proposalIssue == nil
    }

    func refreshProposals() async {
        guard let service, !offline, !locked, inbox != nil else { return }
        let read = UUID()
        proposalRead = read
        let session = generation
        do {
            let caps: ProposalCapabilities = try await service.get("/proposal/v1/capabilities")
            guard session == generation, read == proposalRead, !locked else { return }
            guard caps.phoneProfile else { throw Failure.incompatible }
            capabilities = caps
            capabilityIssue = nil
        } catch {
            guard session == generation, !locked, !cancelled(error) else { return }
            if let fault = error as? Failure, fault == .unauthorized || fault == .insecure {
                fail(fault)
                return
            }
            guard read == proposalRead else { return }
            capabilities = nil
            capabilityIssue = "New Python checks unavailable. Refresh or check the runner on desktop. Existing work is listed separately."
        }
        do {
            let result: ProposalList = try await service.get("/proposal/v1/proposals")
            guard session == generation, read == proposalRead, !locked else { return }
            guard let inbox, Set(result.proposals.map(\.id)).count == result.proposals.count,
                  result.proposals.allSatisfy({ item in inbox.rooms.contains { $0.id == item.roomId && $0.project } })
            else { throw Failure.incompatible }
            let previous = Dictionary(uniqueKeysWithValues: proposals.map { ($0.id, $0) })
            var visible = result.proposals
            for index in visible.indices {
                let prior = previous[visible[index].id]
                visible[index].continueObservation(from: prior)
            }
            proposals = visible.sorted { $0.updatedAt > $1.updatedAt }
            proposalIssue = nil
        } catch {
            guard session == generation, !cancelled(error) else { return }
            let failure = error as? Failure ?? .unknown
            if failure == .unauthorized || failure == .insecure { fail(failure); return }
            guard read == proposalRead else { return }
            if failure == .denied || failure == .incompatible { clearProposals() }
            proposalIssue = "Python proposals unavailable. Refresh or check proposal/1 on desktop."
        }
    }

    func manualPreview(_ input: ManualInput, room: Room) async -> ProposalPreview? {
        if let issue = sharingIssue(room) { notice = issue; return nil }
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

    private func proposalError(_ error: Error, item: Proposal? = nil) {
        guard !cancelled(error) else { return }
        let fault = error as? Failure ?? .unknown
        switch fault {
        case .denied:
            if let item { removeProposal(item.id) }
            notice = "This proposal or review is unavailable. Refresh Work or check device access on desktop."
        case .incompatible:
            clearProposals()
            proposalIssue = "Proposal access changed. Refresh Work or check device access on desktop."
            notice = proposalIssue
        default: fail(fault)
        }
    }

    func decideManual(_ packet: ProposalPreview, input: ManualInput, room: Room, approve: Bool) async -> Bool {
        if approve, let issue = sharingIssue(room) { notice = issue; return false }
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
            if approve {
                state.decision = PendingDecision(intakeId: intake.id, expiresAt: packet.expiresAt)
                try persist(state)
            }
            let result: ProposalDecision = try await service.post(command)
            guard session == generation, var current = local else { return false }
            if approve {
                guard let item = result.proposal, item.roomId == room.id, item.mode == "manual",
                      item.known, current.bindings?[item.id] == nil else { throw Failure.incompatible }
                var bindings = current.bindings ?? [:]
                bindings[item.id] = ApprovalBinding(packet.manifestDigest, connection: service.connection)
                current.bindings = bindings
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
            else if !approve && offline { notice = "Decline delivery uncertain. Nothing was approved here. Refresh before a new review." }
            return false
        }
    }

    func current(_ item: Proposal) -> Bool {
        !locked && !offline && proposalIssue == nil && proposals.contains {
            $0.id == item.id && $0.observation == item.observation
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
            let binding = local?.bindings?[item.id]
            guard manifest.mode == item.mode,
                  try binding?.matches(manifest.digest(), connection: service.connection) != false else { throw Failure.proof }
            var proof: ProposalReceipt?
            if let id = item.receiptId {
                let record: ProposalReceipt = try await service.get(item.path + "/receipts/" + id)
                guard session == generation, current(item) else { return nil }
                try record.validate(for: item, manifest: manifest)
                proof = record
            }
            return ProposalDetail(observation: item.observation, manifest: manifest, receipt: proof, approvedHere: binding != nil)
        } catch {
            if session == generation { proposalError(error, item: item) }
            return nil
        }
    }

    func exportPatch(_ item: Proposal, detail: ProposalDetail) async -> Data? {
        guard current(item), item.observation == detail.observation, item.state == "checked",
              let service, let receipt = detail.receipt else { return nil }
        let session = generation
        do {
            guard let room = inbox?.rooms.first(where: { $0.id == item.roomId }),
                  local?.bindings?[item.id]?.matches(receipt.manifestDigest, connection: service.connection) != false
            else { throw Failure.proof }
            try detail.manifest.validate(room: room, deviceId: service.connection.device.deviceId)
            try receipt.validate(for: item, manifest: detail.manifest)
            let path = item.path + "/receipts/" + receipt.receiptId + "/patch"
            let request = try Endpoint(service.connection.origin).request(path, token: service.connection.device.token, mutation: nil)
            let bytes = try await transport.send(request)
            guard session == generation, current(item), bytes == Data(receipt.diff.utf8),
                  bytes.fingerprint == receipt.diffDigest else { throw Failure.proof }
            return bytes
        } catch {
            if session == generation { proposalError(error, item: item) }
            return nil
        }
    }

    func stopProposal(_ item: Proposal) async {
        guard item.stoppable, var state = local, !locked, retainWarmSession(), !pending.contains(where: { $0.id == "proposal/" + item.id }),
              proposals.contains(where: { $0.id == item.id && $0.observation == item.observation && $0.stoppable }) else { return }
        do {
            let command = try Mutation(item.path + "/stops", ["expected_revision": item.revision])
            state.stops.append(PendingStop(goalId: item.id, revision: item.revision, command: command))
            try persist(state)
            if !offline { await deliverStops() }
        } catch { fail(error) }
    }
}
