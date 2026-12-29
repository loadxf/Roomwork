import SwiftUI
import UniformTypeIdentifiers

struct ProposalRows: View {
    let roomId: String?
    @Environment(Workspace.self) private var store
    var body: some View {
        let items = store.proposals.filter { roomId == nil || roomId == $0.roomId }
        if let issue = store.proposalIssue {
            WarningLine(issue)
            Button("Refresh Python proposals") { Task { await store.refreshProposals() } }.frame(minHeight: 44)
        }
        if !items.isEmpty {
            Heading("Python proposals")
            ForEach(items) { item in
                NavigationLink(value: Route.proposal(item.id)) {
                    VStack(alignment: .leading, spacing: 4) {
                        let project = store.inbox?.rooms.first { $0.id == item.roomId }
                        Text(verbatim: project?.name ?? "Project").font(.headline)
                        Text(verbatim: item.mode == "codex" ? "Codex · desktop grant" : item.mode == "manual" ? "Manual replacement" : "Unknown mode")
                        Text(verbatim: item.label).foregroundStyle(Color.ink)
                        Text(verbatim: item.id).font(.caption.monospaced()).foregroundStyle(Color.slate)
                        if item.uncertain { WarningLine("Outcome or usage unresolved. Inspect status.") }
                    }.multilineTextAlignment(.leading).frame(minHeight: 44)
                }
                ProposalStop(item: item)
                Divider()
            }
        }
    }
}

private struct ProposalStop: View {
    let item: Proposal
    @Environment(Workspace.self) private var store
    var body: some View {
        if store.pending.contains(where: { $0.proposal && $0.goalId == item.id }) {
            Label("Stop pending. Work may continue.", systemImage: "clock").foregroundStyle(Color.danger)
        } else if item.stoppable {
            Button { Task { await store.stopProposal(item) } } label: {
                Label(store.offline ? "Queue Stop" : "Stop", systemImage: "stop.fill")
                    .font(.headline).frame(minHeight: 44).foregroundStyle(Color.danger)
            }.accessibilityHint(Text(verbatim: "Stop proposal \(item.id), revision \(item.revision)"))
        }
    }
}

private struct PatchFile: FileDocument {
    static var readableContentTypes: [UTType] { [UTType(filenameExtension: "patch") ?? .plainText] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct ProposalView: View {
    let id: String
    @Environment(Workspace.self) private var store
    @State private var detail: ProposalDetail?
    @State private var inspecting = false
    @State private var downloading = false
    @State private var exporting = false
    @State private var document: PatchFile?

    private var item: Proposal? { store.proposals.first { $0.id == id } }
    private var identity: String {
        guard let item, store.current(item) else { return "unavailable" }
        return [id, String(item.revision), item.state, item.stopState, item.providerState, item.billingState,
                item.receiptId ?? ""].joined(separator: "/")
    }

    var body: some View {
        Page(title: "Python proposal", shared: true, audience: "Included devices only") {
            if let item, let room = store.inbox?.rooms.first(where: { $0.id == item.roomId }) {
                Heading(room.name)
                Text(verbatim: "\(id) · Revision \(item.revision)").font(.caption.monospaced())
                Text(verbatim: item.label).font(.title3.bold())
                Text(verbatim: item.status)
                Text(verbatim: "Provider · \(item.providerState)\nBilling · \(item.billingState)")
                if item.uncertain {
                    WarningLine("Check this attempt on desktop. A local Stop can’t settle provider activity or charges. Do not resubmit.")
                }
                Button("Check status") { Task { await store.refresh() } }.frame(minHeight: 44)
                if let detail, store.current(item), item.receiptId == detail.receipt?.receiptId {
                    if let receipt = detail.receipt {
                        receiptContent(receipt, item: item, detail: detail)
                    }
                    ManifestContent(packet: detail.manifest, room: room)
                } else if inspecting { ProgressView("Checking access and evidence…") }
                else if store.current(item), item.known {
                    Button("Reload original and evidence") { Task { await inspect() } }.frame(minHeight: 44)
                } else { Text("Refresh access to inspect the original and evidence.") }
                Heading("Activity")
                ForEach(item.timeline.indices, id: \.self) { index in
                    let event = item.timeline[index]
                    let bot = room.specialist(event.actor)
                    Speaker(name: bot?.name ?? event.actor, role: bot?.role ?? event.actor, text: event.text, time: event.createdAt)
                }
                if !item.uncertain && (item.state == "failed" || item.stopState == "stopped") {
                    NavigationLink("Start a fresh private request", value: Route.newTask(item.roomId)).frame(minHeight: 44)
                    Text("A new attempt needs a new review. Codex approval stays on the local desktop.")
                }
            } else { Text("Proposal unavailable. Check the included devices on desktop.") }
        }
        .safeAreaInset(edge: .bottom) {
            if let item, item.stoppable {
                ProposalStop(item: item).padding(8).frame(maxWidth: .infinity).background(Color.page)
            }
        }
        .task(id: identity) { await inspect() }
        .fileExporter(isPresented: $exporting, document: document, contentType: PatchFile.readableContentTypes[0],
                      defaultFilename: "proposal.patch") { result in
            document = nil
            if case .failure = result { store.notice = "Save failed. Choose a writable destination and try again." }
        }
    }

    private func inspect() async {
        detail = nil
        document = nil
        guard let item, store.current(item), item.known else { return }
        inspecting = true
        let result = await store.inspect(item)
        if !Task.isCancelled && store.current(item) { detail = result }
        inspecting = false
    }

    @ViewBuilder private func receiptContent(_ proof: ProposalReceipt, item: Proposal, detail: ProposalDetail) -> some View {
        Heading("Independent checks")
        Text(verbatim: "Receipt \(proof.receiptId)\nManifest \(proof.manifestDigest)").font(.caption.monospaced())
        Text(verbatim: proof.summary)
        ForEach(proof.limitations.indices, id: \.self) { WarningLine(proof.limitations[$0]) }
        ForEach(proof.checks, id: \.name) { check in
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: "\(check.name) · \(check.result)").font(.headline)
                Text(verbatim: check.evidence)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.wash, in: RoundedRectangle(cornerRadius: 12))
        }
        if let candidate = proof.candidate {
            SourceBlock(title: "Changes to source.py", text: proof.diff, digest: proof.diffDigest, diff: true)
            SourceBlock(title: "Candidate checked", text: candidate, digest: proof.candidateDigest)
        }
        if proof.state == "checked" {
            Text("Saving makes a separate sensitive copy. Choose a private local destination. No patch will be applied.")
            Button("Save proposal.patch") {
                downloading = true
                Task {
                    defer { downloading = false }
                    guard let data = await store.exportPatch(item, detail: detail) else { return }
                    document = PatchFile(data: data)
                    exporting = true
                }
            }.buttonStyle(Primary()).disabled(downloading || !store.current(item))
        }
    }
}
