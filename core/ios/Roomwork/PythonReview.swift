import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LiteralEditor: UIViewRepresentable {
    @Binding var buffer: PythonBuffer
    let label: String

    final class Editing: NSObject, UITextViewDelegate {
        var buffer: Binding<PythonBuffer>
        init(buffer: Binding<PythonBuffer>) { self.buffer = buffer }
        func textViewDidChange(_ textView: UITextView) {
            if !buffer.wrappedValue.text.utf8.elementsEqual(textView.text.utf8) {
                buffer.wrappedValue.edit(textView.text)
            }
        }
    }

    func makeCoordinator() -> Editing { Editing(buffer: $buffer) }
    func makeUIView(context: Context) -> UITextView {
        let editor = UITextView()
        editor.delegate = context.coordinator
        editor.accessibilityLabel = label
        Self.configure(editor)
        return editor
    }
    static func configure(_ editor: UITextView) {
        editor.textColor = .label
        editor.backgroundColor = .systemBackground
        editor.smartQuotesType = .no
        editor.smartDashesType = .no
        editor.smartInsertDeleteType = .no
        editor.autocorrectionType = .no
        editor.autocapitalizationType = .none
        editor.spellCheckingType = .no
        editor.allowsEditingTextAttributes = false
        editor.adjustsFontForContentSizeCategory = true
        editor.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 16, weight: .regular))
    }
    func updateUIView(_ editor: UITextView, context: Context) {
        context.coordinator.buffer = $buffer
        if !editor.text.utf8.elementsEqual(buffer.text.utf8) { editor.text = buffer.text }
    }
}

struct ManualView: View {
    let intakeId, roomId: String
    let starts: Set<Int>
    @Environment(Workspace.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var source = PythonBuffer()
    @State private var replacement = PythonBuffer()
    @State private var names = ""
    @State private var importing = false
    @State private var preview: ProposalPreview?
    @State private var confirm = false
    @State private var readingCandidate = false

    private var room: Room? { store.inbox?.rooms.first { $0.id == roomId } }
    private var intake: Intake? { store.inbox?.intakes.first { $0.id == intakeId } }
    private var identifiers: [String] {
        names.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
    }

    private func input(_ item: Intake) -> ManualInput {
        ManualInput(intakeId: intakeId, intakeRevision: item.revision, roomId: roomId,
                    spans: item.spans.filter { starts.contains($0.id) }, source: source.text,
                    manualCandidate: replacement.text, requiredIdentifiers: identifiers)
    }

    var body: some View {
        Page(title: preview == nil ? "Manual replacement" : "Review manual check", audience: "Private review on this phone") {
            if let issue = store.capabilityIssue ?? store.proposalIssue { WarningLine(issue) }
            if store.capabilities?.manualAvailable == false {
                WarningLine("Manual checks unavailable. Check the runner on desktop and refresh before releasing.")
            }
            if let room, let issue = store.sharingIssue(room) {
                WarningLine(issue)
            } else if let room, let item = intake, item.open {
                if let decision = store.local?.decision {
                    WarningLine("Decision pending. Check Work after refresh. Don’t submit again.")
                    if let date = decision.expiresAt.instant { Text("Grant expires \(date, style: .time)") }
                    Button("Check status") { Task { await store.refresh() } }.buttonStyle(TextAction())
                } else if let packet = preview {
                    review(packet, item: item, room: room)
                } else {
                    editor(item, room: room)
                }
            } else {
                WarningLine("The room is unavailable or the request has changed. Return to Private PM for a fresh review.")
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "py") ?? .plainText]) { result in
            do {
                let url = try result.get()
                guard url.isFileURL, url.pathExtension.lowercased() == "py", url.startAccessingSecurityScopedResource()
                else { throw Failure.input }
                defer { url.stopAccessingSecurityScopedResource() }
                let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard properties.isRegularFile == true, properties.isSymbolicLink != true,
                      let count = properties.fileSize, (1...32768).contains(count) else { throw Failure.input }
                let file = try FileHandle(forReadingFrom: url)
                defer { file.closeFile() }
                guard let bytes = try file.read(upToCount: 32769), bytes.count == count else { throw Failure.input }
                if readingCandidate { try replacement.accept(bytes) } else { try source.accept(bytes) }
            } catch {
                let cancelled = (error as? CocoaError)?.code == .userCancelled || error is CancellationError
                if readingCandidate { replacement.importFailed(cancelled: cancelled) }
                else { source.importFailed(cancelled: cancelled) }
                if !cancelled { preview = nil }
            }
        }
        .confirmationDialog("Release this exact manual proposal?", isPresented: $confirm, titleVisibility: .visible) {
            if let packet = preview, let item = intake, let room {
                Button("Release to \(room.name) and check") { decide(packet, item, room, true) }
            }
        } message: {
            Text("The local service stores both texts and runs structural checks. No provider call, execution or apply.")
        }
    }

    @ViewBuilder private func editor(_ item: Intake, room: Room) -> some View {
        Heading(room.name)
        Text(verbatim: input(item).released)
        Text("Only this phone will see the proposal. The owner service stores both texts in plaintext when you request a preview. Use synthetic Python only. Leaving this screen discards unsent file edits.")
        codeField("Original source.py", text: $source, candidate: false)
        if replacement.text.isEmpty && !source.text.isEmpty {
            Button("Start replacement from original") { replacement.edit(source.text) }.buttonStyle(TextAction())
        }
        codeField("Your complete replacement", text: $replacement, candidate: true)
        if !replacement.text.isEmpty && replacement.text.utf8.elementsEqual(source.text.utf8) {
            Text("Change the replacement before continuing.").foregroundStyle(Color.danger)
        }
        Heading("Required definitions")
        Text("Optional. Up to eight distinct top-level function or class names. Separate with commas.")
        TextField("Function or class names", text: $names).textFieldStyle(.roundedBorder)
            .autocorrectionDisabled().textInputAutocapitalization(.never)
        if !ManualInput.validNames(identifiers) { WarningLine("Use unique ASCII Python names, up to 64 characters each.") }
        if input(item).released.utf8.count > 4096 { WarningLine("Select at most 4,096 UTF-8 bytes. Keep all constraints.") }
        Text("Checker inspects both files and required names locally. Behavior stays untested. No charges from a model provider.")
        Button("Send to service for private preview") {
            let submission = input(item)
            Task { preview = await store.manualPreview(submission, room: room) }
        }.buttonStyle(Primary()).disabled(!store.canPrepare || (try? input(item).validate(against: item, room: room)) == nil)
    }

    @ViewBuilder private func codeField(_ label: String, text: Binding<PythonBuffer>, candidate: Bool) -> some View {
        Heading(label)
        if text.wrappedValue.rejectedImport {
            WarningLine("Import failed. Choose a readable UTF-8 .py file up to 32,768 bytes or enter valid text here.")
        }
        Button(candidate ? "Choose replacement file" : "Choose original file") {
            readingCandidate = candidate
            importing = true
        }.buttonStyle(TextAction())
        LiteralEditor(buffer: text, label: label).frame(minHeight: 180)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.slate))
            .accessibilityLabel(Text(verbatim: label))
        Text(verbatim: text.wrappedValue.summary).font(.caption.monospaced())
        if !text.wrappedValue.text.isEmpty && !ManualInput.validText(text.wrappedValue.text) {
            WarningLine("Remove nonprinting characters or shorten this file.")
        }
    }

    @ViewBuilder private func review(_ packet: ProposalPreview, item: Intake, room: Room) -> some View {
        let changed = packet.manifest.audienceEpoch != room.audienceEpoch
            || !packet.manifest.roomName.utf8.elementsEqual(room.name.utf8)
        if changed { WarningLine("Room or audience changed. Edit the files and request a fresh preview.") }
        Button("Decline and keep request private") { decide(packet, item, room, false) }
            .buttonStyle(TextAction()).disabled(!store.writable || changed)
        Text(verbatim: "Grant \(packet.grantId)\n\(packet.manifestDigest)").font(.caption.monospaced())
        if let expiry = packet.expiresAt.instant { Text("Expires \(expiry.formatted())") }
        ManifestContent(packet: packet.manifest, room: room)
        Heading("Private original request")
        Text("Unchecked words stay in Private PM.")
        Text(verbatim: item.text)
        Button("Edit files and review again") { preview = nil }.buttonStyle(TextAction())
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            if let expiry = packet.expiresAt.instant, expiry > timeline.date {
                Button("Release to \(room.name) and check") { confirm = true }.buttonStyle(Primary())
                    .disabled(!store.canPrepare || changed)
            } else { WarningLine(Failure.expired.message) }
        }
    }

    private func decide(_ packet: ProposalPreview, _ item: Intake, _ room: Room, _ approve: Bool) {
        let submission = input(item)
        Task {
            let accepted = await store.decideManual(packet, input: submission, room: room, approve: approve)
            preview = nil
            if accepted { dismiss() }
        }
    }
}

struct ManifestContent: View {
    let packet: ProposalManifest
    let room: Room
    var body: some View {
        Heading(packet.mode == "manual" ? "Manual replacement" : "Desktop-approved Codex attempt")
        Text(verbatim: "\(packet.roomName) · \(packet.roomId)\nAudience revision \(packet.audienceEpoch) · \(packet.version)")
        Heading("Included devices")
        ForEach(packet.participants) { person in
            Text(verbatim: "\(person.name) · \(person.id)")
        }
        Text("Only included devices can read and stop this proposal.")
        Text(verbatim: "PM coordinates. \(room.specialist("Checker")?.name ?? "Checker") checks the texts.")
        if packet.mode == "codex" {
            Text(verbatim: "\(room.specialist("Coder")?.name ?? "Coder") uses one fresh attempt. The provider receives the source, selected request and required names. Usage may continue after Stop.")
        } else { Text("You supply the replacement. No Coder or external model receives it.") }
        Heading("Provider and cost")
        Text(verbatim: "\(packet.provider) · \(packet.payer)")
        if let model = packet.model, let effort = packet.effort { Text(verbatim: "\(model) · \(effort)") }
        ForEach(packet.limitations.indices, id: \.self) { WarningLine(packet.limitations[$0]) }
        Heading("Selected request")
        Text(verbatim: packet.releasedText)
        Heading("PM adds")
        ForEach(packet.pmAdditions.indices, id: \.self) { Text(verbatim: packet.pmAdditions[$0]) }
        Heading("Scope and checks")
        ForEach(packet.permissions.indices, id: \.self) { Text(verbatim: packet.permissions[$0]) }
        Text(verbatim: packet.checks.map { $0.replacingOccurrences(of: "_", with: " ") }.joined(separator: ", "))
        Text(verbatim: "Required definitions · " + (packet.requiredIdentifiers.isEmpty ? "None" : packet.requiredIdentifiers.joined(separator: ", ")))
        SourceBlock(title: "Original \(packet.filename)", text: packet.source, digest: packet.sourceDigest)
        if let manual = packet.manualCandidate {
            SourceBlock(title: "Manual replacement", text: manual, digest: Data(manual.utf8).fingerprint)
        }
    }
}

struct SourceBlock: View {
    let title, text, digest: String
    var diff = false
    var body: some View {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }).map(String.init)
        Heading(title)
        Text(verbatim: "\(PythonBuffer.describe(text))\n\(digest)").font(.caption.monospaced())
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { number in
                let line = lines[number]
                let add = diff && line.hasPrefix("+") && !line.hasPrefix("+++")
                let remove = diff && line.hasPrefix("-") && !line.hasPrefix("---")
                let kind = add ? "Added" : remove ? "Removed" : "Line"
                Text(verbatim: line.isEmpty ? " " : line).font(.footnote.monospaced()).fixedSize(horizontal: false, vertical: true)
                    .padding(4).frame(maxWidth: .infinity, alignment: .leading)
                    .background(add ? Color.wash : remove ? Color.deletion : Color.page)
                    .accessibilityLabel(Text(verbatim: "\(title), \(kind) \(number + 1), \(line)"))
            }
        }
    }
}
