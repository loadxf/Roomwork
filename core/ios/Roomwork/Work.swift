import SwiftUI

struct WorkView: View {
    @Environment(Workspace.self) private var store
    @Binding var selectedTab: DeskTab
    @State private var abandoning: Mutation?
    var body: some View {
        Page(title: "Work", audience: "Your private overview", scrollID: "work-page") {
            if let data = store.inbox {
                let work = data.objectives.sorted { $0.updatedAt > $1.updatedAt }
                let requests = data.intakes.filter(\.open)
                if let command = store.local?.pending, !store.busy {
                    Heading("Response missing")
                    Text("Check activity before retrying. Only the original request can be replayed.")
                    Text(verbatim: command.review(in: data)).font(.body.weight(.medium))
                    if let destination = data.rooms.first(where: { command.path == "/rooms/\($0.id)/notes" }) {
                        NavigationLink("Check notes in \(destination.name)", value: Route.room(destination.id))
                            .buttonStyle(TextAction())
                    } else {
                        Button("Check activity") { Task { await store.refresh() } }.buttonStyle(TextAction())
                    }
                    Button("Retry this exact request") { Task { await store.resumeCommand() } }
                        .buttonStyle(Primary()).disabled(store.offline || !data.localOnly)
                    Button("Remove retry after checking activity") { abandoning = command }
                        .disabled(store.offline || store.reconciledCommand != command.id).buttonStyle(TextAction())
                    Divider()
                }
                ForEach(store.local?.rejectedStops ?? []) { stop in
                    WarningLine("Stop wasn’t accepted for revision \(stop.revision). Work may continue.")
                    Text(verbatim: "Reference · \(stop.id)").font(.caption.monospaced()).foregroundStyle(Color.slate)
                    Button("Check current activity") { Task { await store.refresh() } }.buttonStyle(TextAction())
                    Button("Dismiss this Stop notice") { store.acknowledgeStop(stop) }
                        .disabled(store.offline).buttonStyle(TextAction())
                }
                if !data.runnerAvailable { WarningLine("Runner unavailable. Review work here or check the runner on desktop.") }
                if work.isEmpty && requests.isEmpty && store.proposals.isEmpty {
                    Text("Start a project").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text("Create a room, then ask PM for a change. You decide what the project receives.")
                    if !data.rooms.contains(where: \.project) {
                        NavigationLink("Create project", value: Route.create).buttonStyle(Primary())
                    }
                    Button("Message PM privately") { selectedTab = .pm }.buttonStyle(TextAction())
                    Button("Save a personal item") { selectedTab = .personal }.buttonStyle(TextAction())
                } else {
                    let needs = work.filter(\.needsAttention)
                    if !needs.isEmpty || !requests.isEmpty {
                        Heading("Needs you")
                        rows(needs, data: data)
                        ForEach(requests.sorted { $0.createdAt > $1.createdAt }) { item in
                            Text(verbatim: item.text).lineLimit(3)
                            IntakeLink(item: item)
                            Divider()
                        }
                    }
                    let running = work.filter { $0.waiting && !$0.needsAttention }
                    if !running.isEmpty {
                        Heading("In progress")
                        rows(running, data: data)
                    }
                }
                ProposalRows(roomId: nil)
                if !work.isEmpty {
                    let recent = work.filter { !$0.waiting && !$0.needsAttention }
                    if !recent.isEmpty {
                        Heading("Recent results")
                        rows(recent, data: data)
                    }
                }
            }
        }
        .confirmationDialog("Remove the saved retry?", isPresented: Binding(
            get: { abandoning != nil }, set: { if !$0 { abandoning = nil } }
        ), titleVisibility: .visible, presenting: abandoning) { command in
            Button("Remove retry", role: .destructive) { store.abandon(command.id) }
        } message: { _ in
            Text("Check the original destination first. The request may already have succeeded. Removing this retry won’t undo it or cancel any pending Stop.")
        }
    }

    @ViewBuilder private func rows(_ work: [Objective], data: Inbox) -> some View {
        ForEach(work) { goal in
            if let room = data.rooms.first(where: { $0.id == goal.roomId }) {
                GoalRow(goal: goal, room: room)
                Divider()
            }
        }
    }
}

private extension Mutation {
    func review(in data: Inbox) -> String {
        guard let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return "Request unavailable. Check activity on desktop."
        }
        let text = fields["text"] as? String ?? ""
        if path == "/private/intakes" { return "Private PM\n\(text)" }
        if path == "/private/items" { return "Personal checklist\n\(text)" }
        if path.hasPrefix("/private/items/") {
            let item = data.items.first { path == "/private/items/\($0.id)" }
            let action = (fields["done"] as? Bool) == true ? "Complete" : "Reopen"
            return "\(action) · \(item?.text ?? "Checklist item")"
        }
        if path == "/rooms" { return "Create project · \(fields["name"] as? String ?? "")" }
        if let room = data.rooms.first(where: { path == "/rooms/\($0.id)/notes" }) {
            return "Post note to \(room.name)\n\(text)"
        }
        if let goal = data.objectives.first(where: { path == $0.path + "/retry" }) {
            return "Retry task\n\(goal.releasedText)"
        }
        return "Destination unavailable. Check the original request on desktop."
    }
}

struct GoalRow: View {
    let goal: Objective
    let room: Room
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NavigationLink(value: Route.work(room.id, goal.id)) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: room.name).font(.subheadline.weight(.semibold))
                        Text(verbatim: goal.releasedText).font(.headline).foregroundStyle(Color.ink).lineLimit(3)
                        Text(verbatim: goal.label).font(.subheadline).foregroundStyle(Color.slate)
                        if let date = goal.updatedAt.instant {
                            Text(date, style: .relative).font(.caption).foregroundStyle(Color.slate)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right").accessibilityHidden(true)
                }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            if goal.stoppable { StopButton(goal: goal) }
        }
    }
}

struct StopControl: View {
    let target: String
    let action: () -> Void
    @Environment(Workspace.self) private var store

    var body: some View {
        let label = store.offline ? "Queue Stop" : "Stop"
        Button(action: action) {
            Label(label, systemImage: "stop.fill")
                .font(.headline).fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 44, minHeight: 44).padding(.horizontal, 12)
                .foregroundStyle(Color.danger)
                .background(Color.page, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.danger))
                .contentShape(Rectangle())
        }.accessibilityLabel(Text(verbatim: "\(label) · \(target)"))
    }
}

struct StopButton: View {
    let goal: Objective
    @Environment(Workspace.self) private var store
    var body: some View {
        if store.pending.contains(where: { $0.id == goal.id }) {
            Label("Stop pending", systemImage: "clock").foregroundStyle(Color.danger)
        } else if store.canStop(goal) {
            let excerpt = String(goal.releasedText.prefix(80))
            StopControl(target: "attempt \(goal.attempt) · \(excerpt)") {
                Task { await store.stop(goal) }
            }
        } else {
            Text("Attempt changed or unavailable. Refresh the project room.").font(.subheadline).foregroundStyle(Color.danger)
        }
    }
}

struct GoalView: View {
    let roomId: String
    let id: String
    @Environment(Workspace.self) private var store
    @State private var receipt: Receipt?
    @State private var retry: Objective?

    var body: some View {
        let snapshot = store.rooms[roomId]
        let goal = snapshot?.objectives.first { $0.id == id }
        Page(title: snapshot?.room.name ?? "Work", shared: true, audience: snapshot?.room.readers ?? "Checking room access") {
            if let goal, let room = snapshot?.room {
                Text(verbatim: "Objective \(goal.id)").font(.caption.monospaced())
                if goal.stopState != "active" || !goal.known {
                    WarningLine(goal.label)
                }
                Text(verbatim: goal.releasedText).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("Attempt \(goal.attempt) · Revision \(goal.revision)").font(.subheadline).foregroundStyle(Color.slate)
                if goal.known {
                    Heading("PM report")
                    Text(verbatim: goal.status)
                }
                Text("Isolated starter project. Nothing is applied or pushed.").font(.subheadline).foregroundStyle(Color.slate)
                if goal.receiptId != nil, goal.known {
                    if let receipt, receipt.receiptId == goal.receiptId, receipt.attempt == goal.attempt,
                       receipt.objectiveId == id, receipt.state == goal.state {
                        ReceiptView(receipt: receipt)
                    } else {
                        WarningLine("Proof unavailable. Don’t rely on the status alone.")
                        Button("Check proof again") { Task { receipt = await store.proof(goal) } }
                            .disabled(store.offline).buttonStyle(TextAction())
                    }
                }
                Heading("PM additions")
                ForEach(goal.pmAdditions.indices, id: \.self) { index in Text(verbatim: goal.pmAdditions[index]) }
                Heading("Activity")
                ForEach(goal.timeline.indices, id: \.self) { index in
                    let event = goal.timeline[index]
                    let bot = room.specialist(event.actor)
                    Speaker(name: bot?.name ?? event.actor, role: bot?.role ?? event.actor, text: event.text, time: event.createdAt)
                    Divider()
                }
                if goal.retryable && store.pending.isEmpty {
                    Button("Review retry") { retry = goal }.buttonStyle(Primary())
                        .disabled(!store.writable || store.inbox?.runnerAvailable != true || store.inbox?.localOnly != true)
                } else if goal.stopState == "unconfirmed" {
                    Text("No replacement attempt until the service confirms termination. Check the runner on desktop.")
                }
                Button("Check status") { Task { await store.refresh(); await store.loadRoom(roomId) } }.buttonStyle(TextAction())
            } else if snapshot != nil || store.offline || store.deniedRooms.contains(roomId) {
                Text("This task is unavailable. Refresh access or check Work on desktop.")
                Button("Check room access") { Task { await store.loadRoom(roomId) } }.buttonStyle(TextAction())
            } else { ProgressView("Checking room access…") }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let goal, goal.stoppable {
                StopButton(goal: goal).padding(.horizontal, 16).padding(.vertical, 8)
                    .frame(maxWidth: .infinity).background(Color.page).overlay(alignment: .top) { Divider() }
            }
        }
        .task(id: store.lastSync) { await store.loadRoom(roomId) }
        .task(id: goal?.receiptId) {
            receipt = nil
            if let goal, goal.receiptId != nil { receipt = await store.proof(goal) }
        }
        .confirmationDialog("Start a new attempt?", isPresented: Binding(get: { retry != nil }, set: { if !$0 { retry = nil } }),
                            titleVisibility: .visible, presenting: retry) { previous in
            Button("Retry unchanged request") {
                guard goal?.revision == previous.revision, goal?.retryable == true, store.pending.isEmpty else {
                    store.notice = Failure.stale.message
                    return
                }
                Task { await store.commit { try Mutation(previous.path + "/retry", ["expected_revision": previous.revision]) } }
            }
        } message: { _ in Text("Coder will use the same released text and PM instructions in a new isolated attempt.") }
    }
}

struct ReceiptView: View {
    let receipt: Receipt
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Heading("Result and proof")
            Text(verbatim: "Receipt \(receipt.receiptId)").font(.caption.monospaced())
            ForEach(receipt.limitations.indices, id: \.self) { index in WarningLine(receipt.limitations[index]) }
            Text(verbatim: receipt.summary).font(.headline)
            if receipt.checks.isEmpty { Text("No check evidence returned.") }
            ForEach(receipt.checks.indices, id: \.self) { index in
                let check = receipt.checks[index]
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: "\(check.name) · \(check.result.capitalized)").font(.headline)
                        .foregroundStyle(check.result == "fail" ? Color.danger : Color.ink)
                    Text(verbatim: "Baseline \(check.baseline) · \(check.passed) of \(check.collected) passed")
                    Text(verbatim: check.evidence).font(.body.monospaced())
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.wash, in: RoundedRectangle(cornerRadius: 12))
            }
            if !receipt.diff.isEmpty {
                Heading("Proposed patch")
                Text(verbatim: "Base\n\(receipt.baseDigest)\nCandidate\n\(receipt.candidateDigest)")
                    .font(.caption.monospaced()).textSelection(.enabled)
                let lines = receipt.diff.components(separatedBy: "\n")
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines.indices, id: \.self) { number in
                        let line = lines[number]
                        let add = line.hasPrefix("+") && !line.hasPrefix("+++")
                        let remove = line.hasPrefix("-") && !line.hasPrefix("---")
                        let kind = add ? "Added" : remove ? "Removed" : "Context"
                        Text(verbatim: line.isEmpty ? " " : line)
                            .font(.footnote.monospaced()).fixedSize(horizontal: false, vertical: true)
                            .padding(4).frame(maxWidth: .infinity, alignment: .leading)
                            .background(add ? Color.wash : remove ? Color.deletion : Color.page)
                            .accessibilityLabel(Text(verbatim: "\(kind), patch line \(number + 1), \(line)"))
                    }
                }
            }
        }
    }
}
