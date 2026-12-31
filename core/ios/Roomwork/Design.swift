import SwiftUI

extension Color {
    private static func rgb(_ value: Int) -> UIColor {
        UIColor(red: CGFloat(value >> 16) / 255, green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    private static func themed(_ day: Int, _ night: Int) -> Color {
        Color(uiColor: UIColor { style in rgb(style.userInterfaceStyle == .dark ? night : day) })
    }

    static let forest = Color(uiColor: rgb(0x102F2E))
    static let ivory = Color(uiColor: rgb(0xFAF8F0))
    static let mintInk = Color(uiColor: rgb(0x8DE0D4))
    static let quietMint = Color(uiColor: rgb(0x91B2AB))
    static let orangeFlag = Color(uiColor: rgb(0xFDA758))
    static let page = themed(0xFAF8F0, 0x172523)
    static let ink = themed(0x102F2E, 0xFAF8F0)
    static let action = themed(0x086F68, 0x8DE0D4)
    static let slate = themed(0x52605C, 0xB5C9C2)
    static let danger = themed(0x983E37, 0xFFA99E)
    static let wash = themed(0xE0EBE5, 0x23403B)
    static let deletion = themed(0xF3DED8, 0x492C29)
}

struct PMMark: View {
    @ScaledMetric var side: CGFloat = 36
    var body: some View {
        Canvas { context, size in
            let u = size.width / 12
            let pieces: [(Int, Int, Int, Int, Color)] = [
                (2, 2, 5, 2, Color.ivory), (2, 4, 2, 3, .ivory), (8, 2, 2, 2, .orangeFlag),
                (2, 8, 2, 2, .orangeFlag), (5, 8, 5, 2, .mintInk), (8, 5, 2, 3, .mintInk)
            ]
            for (x, y, w, h, color) in pieces {
                let rect = CGRect(x: CGFloat(x) * u, y: CGFloat(y) * u, width: CGFloat(w) * u, height: CGFloat(h) * u)
                context.fill(Path(rect), with: .color(color))
            }
        }.frame(width: side, height: side).background(Color.forest, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
    }
}

struct Heading: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(verbatim: title).font(.headline).padding(.top, 8).accessibilityAddTraits(.isHeader)
    }
}

struct WarningLine: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.triangle") }
            .font(.subheadline.weight(.medium)).foregroundStyle(Color.forest)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orangeFlag, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct TextAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(enabled ? Color.action : Color.slate)
            .frame(minWidth: 44, minHeight: 44)
            .background(configuration.isPressed ? Color.wash : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }
}

struct Page<Content: View, Footer: View>: View {
    let title: String
    let shared: Bool
    let audience: String
    let scrollID: String
    let content: () -> Content
    let footer: () -> Footer
    @Environment(Workspace.self) private var store
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.verticalSizeClass) private var height

    init(title: String, shared: Bool = false, audience: String, scrollID: String = "page",
         @ViewBuilder content: @escaping () -> Content, @ViewBuilder footer: @escaping () -> Footer = { EmptyView() }) {
        self.title = title
        self.shared = shared
        self.audience = audience
        self.scrollID = scrollID
        self.content = content
        self.footer = footer
    }

    private var audienceLine: some View {
        Label { Text(verbatim: audience) } icon: {
            Image(systemName: shared ? "person.2.fill" : "lock.fill")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(shared ? Color.forest : Color.mintInk)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shared ? Color.orangeFlag : Color.forest, ignoresSafeAreaEdges: [])
        .accessibilityAddTraits(.isHeader)
    }

    var body: some View {
        let inline = height == .compact || size >= .xxxLarge
        VStack(alignment: .leading, spacing: 0) {
            if !inline {
                if store.inbox != nil { ConnectionBar() }
                audienceLine
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if inline {
                        if store.inbox != nil { ConnectionBar(inline: true) }
                        audienceLine
                    }
                    LazyVStack(alignment: .leading, spacing: 16) {
                        content()
                    }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    if inline { footer() }
                }
                .padding(.bottom, inline ? 64 : 24)
            }
            .accessibilityIdentifier(scrollID)
            .scrollDismissesKeyboard(.interactively)
            .background(Color.page)
            .clipped()
            .foregroundStyle(Color.ink)
            .tint(Color.action)
            .refreshable { await store.refresh() }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if !inline { footer() } }
        .background(Color.page.ignoresSafeArea())
        .navigationTitle(Text(verbatim: title)).navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.page, for: .navigationBar, .tabBar)
        .toolbarBackground(.visible, for: .navigationBar, .tabBar)
    }
}

struct Primary: ButtonStyle {
    var onForest = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, minHeight: 44).padding(.horizontal, 12).padding(.vertical, 4)
            .foregroundStyle(onForest ? Color.forest : Color.page)
            .background(onForest ? (enabled ? Color.mintInk : Color.quietMint) : (enabled ? Color.action : Color.slate),
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if !enabled {
                    RoundedRectangle(cornerRadius: 10).inset(by: 3)
                        .stroke(onForest ? Color.forest : Color.page, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

struct Speaker: View {
    let name: String
    let role: String
    let text: String
    let time: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                if role == "PM" { PMMark() }
                else if role == "Owner" {
                    Image(systemName: "person.fill").foregroundStyle(Color.forest)
                        .frame(width: 36, height: 36).background(Color.orangeFlag, in: Circle()).accessibilityHidden(true)
                } else {
                    Image(systemName: role == "checker" ? "checkmark.shield" : "chevron.left.forwardslash.chevron.right")
                        .foregroundStyle(Color.action).frame(width: 36, height: 36)
                        .background(Color.wash, in: RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: name).font(.headline)
                    if name.lowercased() != role.lowercased() { Text(verbatim: role.capitalized).font(.subheadline) }
                    if let date = time.instant {
                        Text(date, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(Color.slate)
                    }
                }
            }
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}

struct Composer: View {
    @Environment(Workspace.self) private var store
    @Environment(\.dynamicTypeSize) private var size
    let key: String
    let prompt: String
    let action: String
    var shared = false
    let submit: (String) async -> Void
    var body: some View {
        let draft = Binding(get: { store.draft(key) }, set: { store.edit(key, text: $0) })
        VStack(alignment: .leading, spacing: 4) {
            if shared { Divider().overlay(Color.slate).padding(.bottom, 8) }
            if draft.wrappedValue.unicodeScalars.count > 16384 {
                Text("Shorten this to 16,384 characters.").foregroundStyle(shared ? Color.danger : Color.orangeFlag)
            }
            Text(verbatim: prompt).font(.subheadline.weight(.semibold))
                .foregroundStyle(shared ? Color.ink : Color.ivory).accessibilityHidden(true)
            TextField(prompt, text: draft, prompt: Text(verbatim: prompt).foregroundColor(Color.slate), axis: .vertical)
                .accessibilityIdentifier("composer")
                .accessibilityLabel(Text(verbatim: prompt)).textFieldStyle(.plain)
                .foregroundStyle(Color.ink).tint(Color.action).padding(10).frame(minHeight: 44)
                .background(Color.page, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.slate))
                .lineLimit(1...(size >= .xxxLarge ? 2 : 6))
                .autocorrectionDisabled().textInputAutocapitalization(.sentences)
                .disabled(store.busy || store.local?.pending?.draft == key)
            Button {
                let text = draft.wrappedValue
                Task { await submit(text) }
            } label: { Label(action, systemImage: shared ? "door.left.hand.open" : "lock") }
                .buttonStyle(Primary(onForest: !shared)).disabled(!store.writable || !draft.wrappedValue.sendableText)
        }.padding(.horizontal, 16).padding(.vertical, 12)
            .background(shared ? Color.page : Color.forest, ignoresSafeAreaEdges: [])
    }
}
