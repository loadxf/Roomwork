import SwiftUI

struct RoomsView: View {
    @Environment(Workspace.self) private var store
    @State private var search = ""
    var body: some View {
        Page(title: "Rooms", audience: "Your projects") {
            NavigationLink(value: Route.create) { Label("Create project", systemImage: "plus") }.buttonStyle(Primary())
            NavigationLink(value: Route.bots) { Label("Bots and roles", systemImage: "person.2") }.buttonStyle(TextAction())
            if let inbox = store.inbox {
                let projects = inbox.rooms.filter(\.project)
                if projects.isEmpty {
                    Heading("Start with a project")
                    Text("Give it a name and choose your Coder and Checker. Each room has its own starter copy.")
                } else {
                    Text("Find a project").font(.subheadline.weight(.medium)).accessibilityHidden(true)
                    TextField("Find a project", text: $search).textFieldStyle(.roundedBorder)
                    let matches = projects.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
                    if matches.isEmpty { Text("No project matches this name.") }
                    ForEach(matches) { room in
                        NavigationLink(value: Route.room(room.id)) {
                            HStack {
                                Image(systemName: "door.left.hand.open").accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: room.name).font(.headline).foregroundStyle(Color.ink)
                                    Text(verbatim: room.activity(objectives: inbox.objectives, proposals: store.proposals))
                                        .foregroundStyle(Color.slate).font(.subheadline)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").accessibilityHidden(true)
                            }.frame(minHeight: 48).contentShape(Rectangle())
                        }.accessibilityIdentifier("room-" + room.id)
                        Divider()
                    }
                }
            }
        }
    }
}

struct NewRoomView: View {
    @Environment(Workspace.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var coder = ""
    @State private var checker = ""
    var body: some View {
        Page(title: "New project", audience: "Only you and your local team") {
            Heading("Project name")
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).accessibilityLabel("Project name")
            Text("Creates an isolated copy of the starter project. No live repository is connected.")
            Heading("Name the specialists")
            Text("Coder").font(.subheadline.weight(.medium)).accessibilityHidden(true)
            TextField("Coder", text: $coder).textFieldStyle(.roundedBorder)
            Text("Proposes a patch in isolation.").foregroundStyle(Color.slate)
            Text("Checker").font(.subheadline.weight(.medium)).accessibilityHidden(true)
            TextField("Checker", text: $checker).textFieldStyle(.roundedBorder)
            Text("Checks the exact candidate and records evidence. Leave names blank to use the role names.")
                .foregroundStyle(Color.slate)
            let input = NewRoom(name: name, coderName: coder.isEmpty ? nil : coder, checkerName: checker.isEmpty ? nil : checker)
            let issue = input.issue(in: store.inbox?.rooms ?? [])
            if let issue, !name.isEmpty || !coder.isEmpty || !checker.isEmpty { WarningLine(issue) }
            Button("Create project") {
                Task {
                    if await store.commit({ try Mutation("/rooms", input) }) { dismiss() }
                }
            }.buttonStyle(Primary()).disabled(issue != nil || !store.writable)
        }
    }
}

struct BotsView: View {
    @Environment(Workspace.self) private var store
    var body: some View {
        Page(title: "Bots", audience: "Across your projects") {
            Speaker(name: "PM", role: "PM", text: "Coordinates requests and reports progress. Can’t write code or approve releases.", time: "")
            if let data = store.inbox {
                Text(verbatim: data.runnerDetail).font(.subheadline)
                Text(data.runnerAvailable ? "Runner available" : "Runner offline")
                ForEach(data.rooms.filter(\.project)) { room in
                    Divider()
                    NavigationLink(value: Route.room(room.id)) { Heading(room.name) }.buttonStyle(TextAction())
                    ForEach(room.bots) { bot in
                        let description = bot.role == "coder" ? "Proposes isolated changes." :
                            bot.role == "checker" ? "Runs independent checks." : "Role unavailable."
                        Speaker(name: bot.name, role: bot.role, text: description, time: "")
                        ForEach(data.objectives.filter { $0.roomId == room.id && $0.stopState == "active" &&
                            ((bot.role == "coder" && ["running", "ready"].contains($0.state)) ||
                             (bot.role == "checker" && $0.state == "verifying")) }) { goal in
                            GoalRow(goal: goal, room: room)
                        }
                    }
                }
            }
        }
    }
}

struct PersonalView: View {
    @Environment(Workspace.self) private var store
    var body: some View {
        Page(title: "Personal", audience: "Only you. No project bots.") {
            if let data = store.inbox {
                if let personal = data.rooms.first(where: \.personal) {
                    NavigationLink(value: Route.room(personal.id)) {
                        Label("Private notes", systemImage: "note.text")
                    }.buttonStyle(TextAction())
                }
                Heading("Checklist")
                if data.items.isEmpty { Text("Add something to remember. No reminders or messages will be sent.") }
                ForEach(data.items.sorted { !$0.done && $1.done }) { item in
                    Button {
                        Task {
                            let change = ItemUpdate(done: !item.done, expectedRevision: item.revision)
                            await store.commit { try Mutation("/private/items/\(item.id)", change) }
                        }
                    } label: {
                        HStack(alignment: .top) {
                            Image(systemName: item.done ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
                            Text(verbatim: item.text).strikethrough(item.done).foregroundStyle(Color.ink)
                                .multilineTextAlignment(.leading)
                        }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("checklist-" + item.id)
                    .accessibilityLabel(Text(verbatim: item.text))
                    .accessibilityValue(item.done ? "Completed" : "Open")
                    .accessibilityHint(item.done ? "Mark open" : "Mark complete").disabled(!store.writable)
                    Divider()
                }
            }
        } footer: {
            Composer(key: "checklist", prompt: "Add a private item", action: "Save to checklist") { text in
                await store.commit { try Mutation("/private/items", ["text": text], draft: "checklist") }
            }
        }
    }
}

struct RoomView: View {
    let id: String
    @Environment(Workspace.self) private var store
    @State private var chat = false

    var body: some View {
        let room = store.inbox?.rooms.first { $0.id == id }
        let conversation = store.rooms[id]
        Page(title: room?.name ?? "Room", shared: room?.project == true,
             audience: room?.project == true ? "Project room · " + (room?.readers ?? "") : "Only you") {
            if let data = conversation, let room, data.room == room {
                if room.project {
                    if let issue = store.sharingIssue(room) { WarningLine(issue) }
                    Picker("Room view", selection: $chat) {
                        Text("Work").tag(false)
                        Text("Chat").tag(true)
                    }.pickerStyle(.segmented)
                    NavigationLink(value: Route.newTask(id)) {
                        Label("New task via Private PM", systemImage: "lock.bubble")
                    }.buttonStyle(TextAction())
                    if !chat {
                        ProposalRows(roomId: id)
                        if data.objectives.isEmpty && !store.proposals.contains(where: { $0.roomId == id }) {
                            Text("No tasks yet. Draft a request privately and review exactly what this room will receive.")
                        }
                        ForEach(data.objectives.sorted { $0.updatedAt > $1.updatedAt }) { goal in
                            GoalRow(goal: goal, room: room)
                            Divider()
                        }
                    }
                }
                if chat || room.personal {
                    if room.project {
                        ForEach(data.objectives.filter(\.stoppable)) { goal in GoalRow(goal: goal, room: room) }
                        Text("Notes stay in this room. They don’t start or change work.").font(.subheadline).foregroundStyle(Color.slate)
                    }
                    let entries = entries(in: data)
                    if entries.isEmpty { Text(room.personal ? "Save a private thought here." : "Start a project conversation with a note.") }
                    ForEach(entries) { entry in
                        Speaker(name: entry.name, role: entry.role, text: entry.text, time: entry.time)
                        if let goal = entry.goal {
                            NavigationLink("Open task", value: Route.work(id, goal)).buttonStyle(TextAction())
                        }
                        Divider()
                    }
                }
            } else if store.deniedRooms.contains(id) {
                WarningLine(Failure.denied.message)
                Button("Check room access") { Task { await store.loadRoom(id) } }.buttonStyle(TextAction())
            } else if store.offline || room == nil {
                Text("Room unavailable. Check your connection and refresh.")
            } else { ProgressView("Loading room…") }
        } footer: {
            if let room, conversation?.room == room, store.sharingIssue(room) == nil, chat || room.personal {
                let key = "note/\(id)/\(room.audienceEpoch)"
                Composer(key: key, prompt: room.personal ? "A private thought" : "Write a room note",
                         action: room.personal ? "Save privately" : "Post to \(room.name)", shared: room.project) { text in
                    await store.commit {
                        try Mutation("/rooms/\(id)/notes", NoteInput(text: text, audienceEpoch: room.audienceEpoch), draft: key)
                    }
                }.id(key)
            }
        }
        .task(id: store.lastSync) { await store.loadRoom(id) }
    }

    private struct Entry: Identifiable {
        let id, name, role, text, time: String
        let goal: String?
    }

    private func entries(in data: Conversation) -> [Entry] {
        var rows = data.notes.map { Entry(id: $0.id, name: "You", role: "Owner", text: $0.text, time: $0.createdAt, goal: nil) }
        for goal in data.objectives {
            rows.append(Entry(id: goal.id, name: "You", role: "Owner", text: goal.releasedText, time: goal.createdAt, goal: goal.id))
            for (index, event) in goal.timeline.enumerated() {
                let bot = data.room.specialist(event.actor)
                rows.append(Entry(id: "\(goal.id)/\(goal.attempt)/\(index)", name: bot?.name ?? event.actor,
                                  role: bot?.role ?? event.actor, text: event.text, time: event.createdAt, goal: goal.id))
            }
        }
        return rows.enumerated().sorted {
            $0.element.time == $1.element.time ? $0.offset > $1.offset : $0.element.time > $1.element.time
        }.map(\.element)
    }
}

