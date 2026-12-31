import SwiftUI

struct PMView: View {
    @Environment(Workspace.self) private var store
    @State private var thought = false
    var body: some View {
        Page(title: "Private PM", audience: "Private to you and PM", scrollID: "pm-page") {
            HStack {
                PMMark()
                Text("PM coordinates. You choose what leaves this conversation.").font(.subheadline)
            }
            if let data = store.inbox {
                Text(verbatim: "Intake · \(data.provider)").foregroundStyle(Color.slate).font(.subheadline)
                Text("For Python, send the request here first. Add the file separately during review. Keep source out of the message.")
                if data.intakes.isEmpty {
                    Heading("What needs doing?")
                    Text("Write your request and any private context here. Put separate instructions on their own lines to review them individually.")
                }
                ForEach(data.intakes.sorted { $0.createdAt > $1.createdAt }) { item in
                    Speaker(name: "You", role: "Owner", text: item.text, time: item.createdAt)
                    IntakeLink(item: item)
                    Divider()
                }
            }
        } footer: {
            VStack(spacing: 0) {
                Divider().overlay(Color.slate)
                Picker("Message purpose", selection: $thought) {
                    Text("Request").tag(false)
                    Text("Thought").tag(true)
                }.pickerStyle(.segmented).padding(.horizontal, 16).padding(.vertical, 8)
                let key = thought ? "thought" : "request"
                Composer(key: key, prompt: thought ? "A thought for later" : "Message PM privately",
                         action: thought ? "Keep as thought" : "Send to PM") { text in
                    await store.commit { try Mutation("/private/intakes", PrivateInput(text: text, intent: key), draft: key) }
                }.id(key)
            }.background(Color.page)
        }
    }
}

struct IntakeLink: View {
    let item: Intake
    var body: some View {
        if item.open {
            NavigationLink(value: Route.intake(item.id)) {
                Label(item.route == "ambiguous" ? "Several rooms match. Choose privately." : "Review what to share",
                      systemImage: "lock.shield")
            }.buttonStyle(TextAction())
        } else if item.route == "released", let room = item.roomId, let goal = item.objectiveId {
            NavigationLink("Open released task", value: Route.work(room, goal)).buttonStyle(TextAction())
        } else if item.route == "released" {
            Label("Released. Check Work on an included device.", systemImage: "checkmark")
        } else {
            Label(item.intent == "thought" ? "Kept private" : "Routing unavailable", systemImage: "lock")
                .foregroundStyle(Color.slate)
        }
    }
}

struct TaskIntake: View {
    let roomId: String
    @Environment(Workspace.self) private var store
    @State private var sent: String?
    var body: some View {
        if let sent {
            HandoffView(id: sent, proposed: roomId)
        } else {
            let room = store.inbox?.rooms.first { $0.id == roomId }
            let key = "task/\(roomId)"
            Page(title: "New task", audience: "Private to you and PM", scrollID: "task-intake-page") {
                Heading("Draft for \(room?.name ?? "this project")")
                Text("First send your request privately. Then choose the exact lines to share. Include constraints and keep personal details on separate lines.")
                Text("This starts a separate request. It won’t change an existing task.")
            } footer: {
                Composer(key: key, prompt: "Describe the change", action: "Send privately to PM") { text in
                    if await store.commit({ try Mutation("/private/intakes", PrivateInput(text: text, intent: "request"), draft: key) }) {
                        sent = store.lastIntake
                    }
                }.disabled(room?.project != true)
            }
        }
    }
}

struct HandoffView: View {
    let id: String
    var proposed: String?
    @Environment(Workspace.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var destination: String?
    @State private var selected: Set<Int> = []
    @State private var preview: Preview?
    @State private var confirming = false
    @State private var completed = false

    var body: some View {
        Page(title: preview == nil ? "Choose what to share" : "Review release", audience: "Still in Private PM") {
            if let data = store.inbox, let item = data.intakes.first(where: { $0.id == id }) {
                if !item.open {
                    if item.route == "released" { Heading("Released to the project") }
                    IntakeLink(item: item)
                } else if let pending = store.local?.decision {
                    WarningLine("A decision is awaiting confirmation. Check Work before sharing again.")
                    if let expiry = pending.expiresAt.instant { Text("Without a receipt, new reviews reopen after \(expiry, style: .time).") }
                    Button("Check status") { Task { await store.refresh() } }.buttonStyle(TextAction())
                } else if completed {
                    Text("Decision sent. Refresh Private PM to see the current result.")
                } else if let preview, let room = data.rooms.first(where: { $0.id == destination }) {
                    review(preview, room: room, item: item, data: data)
                } else {
                    choose(item, data: data)
                }
            } else { Text("Request unavailable. Refresh Private PM.") }
        }
        .confirmationDialog("Share this exact excerpt and start isolated work?", isPresented: $confirming, titleVisibility: .visible) {
            if let preview, let data = store.inbox, let item = data.intakes.first(where: { $0.id == id }),
               let room = data.rooms.first(where: { $0.id == destination }) {
                Button("Share with \(room.name) and start") { decide(preview, item: item, room: room, approve: true) }
            }
        } message: { Text("The room receives the reviewed text and PM additions. This can’t be recalled.") }
    }

    @ViewBuilder private func choose(_ item: Intake, data: Inbox) -> some View {
        Heading(item.route == "ambiguous" ? "Several rooms match. Nothing shared." : "Choose a room for this request")
        if let proposed, let room = data.rooms.first(where: { $0.id == proposed }) {
            Text(verbatim: "Started from \(room.name). Confirm your choice below.")
        }
        let projects = data.rooms.filter(\.project)
        if projects.isEmpty {
            NavigationLink("Create a project", value: Route.create).buttonStyle(TextAction())
        }
        ForEach(projects) { room in
            Button {
                destination = room.id
                selected = []
            } label: {
                HStack {
                    Image(systemName: destination == room.id ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: room.name).font(.headline)
                        if item.candidateRoomIds.contains(room.id) { Text("PM match").font(.subheadline) }
                    }
                    Spacer()
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.accessibilityValue(destination == room.id ? "Selected" : "Not selected")
        }
        Button("Keep everything private") { dismiss() }.buttonStyle(TextAction())
        Heading("Original request")
        Text(verbatim: item.text)
        Heading("Select complete excerpts")
        Text("Include every constraint. Anything left unchecked stays in Private PM. For different wording, write a fresh request.")
            .font(.subheadline).foregroundStyle(Color.slate)
        ForEach(item.spans) { span in
            Toggle(isOn: Binding(get: { selected.contains(span.id) }, set: { value in
                if value { selected.insert(span.id) } else { selected.remove(span.id) }
            })) { Text(verbatim: span.quote) }.frame(minHeight: 44).disabled(destination == nil)
            Divider()
        }
        if !data.localOnly { WarningLine("Local configuration changed. Check the runner and provider on desktop.") }
        if selected.count > 32 { WarningLine("Choose up to 32 excerpts.") }
        Heading("Choose the work")
        let issue = projects.first { $0.id == destination }.flatMap { store.sharingIssue($0) }
        if let issue { WarningLine(issue) }
        if let issue = store.capabilityIssue { WarningLine(issue) }
        if let destination, store.capabilities?.manualAvailable == true {
            NavigationLink("Add Python file and replacement", value: Route.manual(item.id, destination, selected))
                .buttonStyle(Primary()).disabled(issue != nil || !store.canPrepare || !(1...32).contains(selected.count))
        } else if destination == nil {
            Text("Choose a room and excerpts above to add a Python file or use the starter.")
        } else {
            Text(store.proposalIssue ?? "Manual Python checks unavailable. Check the runner on desktop and refresh.")
        }
        Text("For one Codex attempt, open this private request on the local admin desktop. Add the file there, include this device and review the provider and subscription before granting access. No file is transferred from here.")
            .font(.subheadline).foregroundStyle(Color.slate)
        Heading("Deterministic starter")
        Text("CSV and JSON export exercises only. No supplied file or external provider.")
        Button("Review starter release") {
            guard let room = projects.first(where: { $0.id == destination }) else { return }
            let selection = selected
            Task {
                let result = await store.preview(item, room: room, selected: selection)
                if selected == selection && destination == room.id { preview = result }
            }
        }.buttonStyle(Primary()).disabled(!store.writable || !data.runnerAvailable || !data.localOnly
                                        || issue != nil || destination == nil || !(1...32).contains(selected.count))
        if !data.runnerAvailable { WarningLine("Starter unavailable. Check the runner on desktop, then refresh.") }
    }

    @ViewBuilder private func review(_ packet: Preview, room: Room, item: Intake, data: Inbox) -> some View {
        let m = packet.manifest
        Heading("Proposed for \(m.roomName)")
        Button("Decline and keep private") { decide(packet, item: item, room: room, approve: false) }
            .buttonStyle(TextAction()).disabled(!store.writable)
        Heading("What the room will see")
        Text(verbatim: m.releasedText).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Color.wash, in: RoundedRectangle(cornerRadius: 12))
        Heading("PM adds")
        ForEach(m.pmAdditions.indices, id: \.self) { i in Text(verbatim: m.pmAdditions[i]) }
        Heading("Readers")
        Text(verbatim: m.audience.joined(separator: ", "))
        Text(verbatim: "Room \(m.roomId) · Audience \(m.audienceEpoch) · Policy \(m.policyRevision)").font(.caption.monospaced())
        Heading("Execution and disclosure")
        Text(verbatim: "Runner · \(m.runner)\nProject · \(m.template)\nProvider · \(m.provider)\nFiles · None")
        Text("This release schedules isolated work. No provider transfer, apply or push.")
        Text(verbatim: packet.manifestDigest).font(.caption.monospaced())
        Divider()
        Label("Private original", systemImage: "lock").font(.headline)
        Text(verbatim: item.text)
        Button("Edit choice or excerpts") { preview = nil }.buttonStyle(TextAction()).disabled(store.busy)
        if !data.runnerAvailable { WarningLine("Runner unavailable. Check on desktop, then refresh.") }
        if let issue = store.sharingIssue(room) {
            WarningLine(issue)
        } else if m.audienceEpoch != room.audienceEpoch || !m.roomName.utf8.elementsEqual(room.name.utf8) || !data.localOnly {
            WarningLine("The audience or service changed. Request a fresh preview.")
        } else if let expiry = packet.expiresAt.instant {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if expiry <= context.date {
                    WarningLine(Failure.expired.message)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Expires \(expiry, style: .time)").font(.subheadline)
                        Button("Share with \(m.roomName)") { confirming = true }.buttonStyle(Primary())
                            .disabled(!store.writable || !data.runnerAvailable)
                    }
                }
            }
        }
    }

    private func decide(_ packet: Preview, item: Intake, room: Room, approve: Bool) {
        Task {
            let success = await store.decide(packet, intake: item, room: room, selected: selected, approve: approve)
            preview = nil
            selected = []
            destination = nil
            if success && !approve { dismiss() }
            completed = success
        }
    }
}
