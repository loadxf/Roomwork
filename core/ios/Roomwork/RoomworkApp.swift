import SwiftUI

@main
@MainActor
struct RoomworkApp: App {
    @State private var store: Workspace = {
        #if DEBUG && targetEnvironment(simulator)
        if SlowRecovery.enabled {
            return Workspace(vault: PairedFixture(), transport: SlowRecovery())
        }
        if PairedFixture.enabled {
            observeOffline("init-paired")
            return Workspace(vault: PairedFixture(), transport: PairedTransport())
        }
        if UnpairedFixture.enabled {
            observeOffline(ProcessInfo.processInfo.arguments.contains("-OfflinePairingFixture") ? "init-unpaired" : "init-hosted")
            return Workspace(vault: UnpairedFixture(), transport: UnpairedFixture())
        }
        #endif
        return Workspace(vault: PhoneVault(), transport: HTTPS())
    }()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ZStack {
                Group {
                    if store.locked {
                        LockedView()
                            #if DEBUG && targetEnvironment(simulator)
                            .onAppear { observeOffline("view-locked") }
                            #endif
                    } else if store.inbox != nil {
                        Desk()
                            #if DEBUG && targetEnvironment(simulator)
                            .onAppear { observeOffline("view-desk") }
                            #endif
                    } else {
                        PairView()
                            #if DEBUG && targetEnvironment(simulator)
                            .onAppear { observeOffline("view-pair") }
                            #endif
                    }
                }
                .environment(store)
                .tint(Color.action)
                .privacySensitive()
                .accessibilityHidden(phase != .active)
                if phase != .active {
                    Color.forest.ignoresSafeArea()
                    ViewThatFits {
                        Label("Roomwork locked", systemImage: "lock.fill").fixedSize()
                        Image(systemName: "lock.fill").accessibilityLabel("Roomwork locked")
                    }.foregroundStyle(Color.ivory).padding()
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            .modifier(FixtureAppearance())
            #endif
            .onChange(of: store.notice) { _, message in
                if phase == .active, let message {
                    UIAccessibility.post(notification: .announcement, argument: message)
                }
            }
            .onChange(of: phase, initial: true) { _, value in
                store.setRecoveryActive(value == .active)
                if value == .background { store.sleep() }
            }
            .task(id: phase) {
                #if DEBUG && targetEnvironment(simulator)
                switch phase {
                case .active: observeOffline("active")
                case .inactive: observeOffline("inactive")
                case .background: observeOffline("background")
                @unknown default: observeOffline("unknown")
                }
                #endif
                guard phase == .active else { return }
                if store.locked {
                    #if DEBUG && targetEnvironment(simulator)
                    observeOffline("wake")
                    #endif
                    await store.wake()
                    #if DEBUG && targetEnvironment(simulator)
                    observeOffline("woke")
                    #endif
                } else if store.inbox != nil { await store.refresh() }
                #if DEBUG && targetEnvironment(simulator)
                observeOffline(store.locked ? "locked" : (store.inbox != nil ? "paired" : "unpaired"))
                #endif
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    if store.local != nil && !store.vaultFailure { await store.refresh() }
                }
            }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
private struct FixtureAppearance: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        let args = ProcessInfo.processInfo.arguments
        let paired = PairedFixture.enabled
        let pairing = args.contains("-OfflinePairingFixture")
        if paired != pairing && args.contains("-VisualFixture") {
            let size: DynamicTypeSize = args.contains(UIContentSizeCategory.accessibilityMedium.rawValue) ? .accessibility1 :
                args.contains(UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue) ? .accessibility5 :
                args.contains(UIContentSizeCategory.extraExtraExtraLarge.rawValue) ? .xxxLarge : .large
            content.overlay(alignment: .topLeading) {
                FixtureTraits().allowsHitTesting(false)
            }
            .preferredColorScheme(args.contains("-FixtureDark") ? .dark : .light)
            .dynamicTypeSize(size)
        } else {
            content
        }
    }
}

private struct FixtureTraits: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let color = scheme == .dark ? "dark" : "light"
        let type = size == .accessibility1 ? "ax1" : size == .accessibility5 ? "ax5" :
            size == .xxxLarge ? "xxxl" : size == .large ? "large" : "other"
        let shape = height == .compact ? "compact" : (height == .regular ? "regular" : "other")
        // A known point in the unmodified screen image disambiguates upright and inverted frames.
        Color(.sRGB, red: 1, green: 0, blue: 1).frame(width: 4, height: 4)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("fixture-traits-\(color)-\(type)-\(shape)")
            .accessibilityLabel("Offline display")
            .accessibilityHidden(phase != .active)
    }
}

private func observeOffline(_ stage: String) {
    let info = ProcessInfo.processInfo
    guard !info.arguments.contains("-VerifySimulatorLaunch") else { return }
    guard info.environment["ROOMWORK_OFFLINE_TEST"] == "1" || info.arguments.contains("-OfflinePairedFixture")
        || info.arguments.contains("-OfflinePairingFixture") else { return }
    NSLog("RWAPP:%@", stage)
}

private final class PairedFixture: Vault {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-OfflinePairedFixture") }
    private var state: LocalState? = {
        let phone = Device(token: UUID().uuidString, deviceId: "dev_demo", expiresAt: "2099-01-01T00:00:00Z", admin: false)
        return LocalState(connection: Connection(origin: "https://fixture.invalid:8766", device: phone))
    }()

    func load() throws -> LocalState? { state }
    func save(_ state: LocalState) throws { self.state = state }
    func clear() throws { state = nil }
}

private actor SlowRecovery: Transport {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-SlowOfflineRecovery") }
    @MainActor static var checks = 0
    @MainActor static var checksAtPrompt: Int?

    func send(_ request: URLRequest) async throws -> Data {
        guard request.url?.host == "fixture.invalid", request.httpMethod == "GET",
              request.url?.path == "/local/v1/private/snapshot" else { throw Failure.denied }
        let initial = await MainActor.run {
            Self.checks += 1
            return Self.checks == 1
        }
        if !initial { try await Task.sleep(for: .seconds(8)) }
        throw Failure.offline
    }
}

private actor PairedTransport: Transport {
    private var snapshot: Data?

    private struct Change: Decodable {
        let expectedRevision: Int
        let done: Bool
    }

    func send(_ request: URLRequest) async throws -> Data {
        guard request.url?.host == "fixture.invalid", request.value(forHTTPHeaderField: "Authorization") != nil
        else { throw Failure.denied }
        if request.httpMethod == "POST" {
            guard let body = request.httpBody, let snapshot,
                  var inbox = try JSONSerialization.jsonObject(with: snapshot) as? [String: Any],
                  var items = inbox["items"] as? [[String: Any]],
                  let index = items.firstIndex(where: {
                      guard let id = $0["item_id"] as? String else { return false }
                      return request.url?.path == "/local/v1/private/items/" + id
                  }) else { throw Failure.denied }
            let change: Change = try Service.decode(body)
            guard items[index]["revision"] as? Int == change.expectedRevision else { throw Failure.stale }
            items[index]["done"] = change.done
            items[index]["revision"] = change.expectedRevision + 1
            inbox["items"] = items
            self.snapshot = try JSONSerialization.data(withJSONObject: inbox)
            return try JSONSerialization.data(withJSONObject: items[index])
        }
        guard request.httpMethod == "GET" else { throw Failure.offline }
        let key: String
        switch request.url?.path {
        case "/local/v1/private/snapshot":
            if let snapshot { return snapshot }
            key = "FIXTURE_INBOX"
        case "/local/v1/rooms/room_demo/snapshot": key = "FIXTURE_ROOM"
        case "/proposal/v1/capabilities": key = "FIXTURE_CAPS"
        case "/proposal/v1/proposals": key = "FIXTURE_LIST"
        default: throw Failure.offline
        }
        guard let value = ProcessInfo.processInfo.environment[key] else { throw Failure.offline }
        if key == "FIXTURE_INBOX" { snapshot = Data(value.utf8) }
        return Data(value.utf8)
    }
}

struct LaunchMarker {
    private(set) var emitted = false

    mutating func write(in directory: URL, id: UUID) throws {
        guard !emitted else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(id.uuidString)
        let staging = directory.appendingPathComponent(UUID().uuidString)
        try Data("ready".utf8).write(to: staging, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: staging)
        do {
            try handle.synchronize()
        } catch {
            // Preserve the original synchronization failure if close also fails.
            try? handle.close()
            throw error
        }
        try handle.close()
        try FileManager.default.moveItem(at: staging, to: url)
        emitted = true
    }
}

private struct UnpairedFixture: Vault, Transport {
    @MainActor private static var marker = LaunchMarker()
    @MainActor static func markVisible() {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-OfflinePairingFixture"),
              let i = args.firstIndex(of: "-VerifySimulatorLaunch"), args.indices.contains(i + 1),
              let id = UUID(uuidString: args[i + 1]),
              let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        do {
            try marker.write(in: directory, id: id)
        } catch {
            // The launch verifier fails without the marker. Never write to a closed console pipe.
            return
        }
    }

    static var enabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-OfflinePairingFixture")
            || ProcessInfo.processInfo.environment["ROOMWORK_OFFLINE_TEST"] == "1"
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
    func load() throws -> LocalState? { nil }
    func save(_ state: LocalState) throws { throw Failure.storage }
    func clear() throws { throw Failure.storage }
    func send(_ request: URLRequest) async throws -> Data { throw Failure.offline }
}
#endif

struct LockedView: View {
    @Environment(Workspace.self) private var store
    @Environment(\.scenePhase) private var phase

    private func checkAccess(_ request: UUID) async {
        let previous = store.notice
        guard request == store.recoveryRequest else { return }
        await store.retryAccess(request)
        if phase == .active, !Task.isCancelled, store.locked, let message = store.notice, message == previous {
            // A cancelled transport can leave the previous notice unchanged.
            UIAccessibility.post(notification: .announcement, argument: "Still locked. Last access message. " + message)
        }
    }

    var body: some View {
        let request = phase == .active ? store.recoveryRequest : nil
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Roomwork").font(.title2.bold()).foregroundStyle(Color.ivory)
                        .accessibilityAddTraits(.isHeader)
                    Label("Locked until access is confirmed", systemImage: "lock.fill")
                        .font(.subheadline.weight(.medium)).foregroundStyle(Color.mintInk)
                        .accessibilityAddTraits(.isHeader)
                }.padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.forest, ignoresSafeAreaEdges: [])
                VStack(alignment: .leading, spacing: 16) {
                    if store.accessChecked {
                        WarningLine(store.notice ?? "Check access on desktop.")
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("access-warning")
                        Text("If a Stop is pending, check Work on desktop. This phone can’t confirm termination while disconnected.")
                            .accessibilityIdentifier("stop-disclaimer")
                        Button("Check access again") {
                            if let request { Task { await checkAccess(request) } }
                        }.buttonStyle(Primary()).disabled(request == nil)
                        ResetButton()
                        Text("Checking access…")
                            .accessibilityIdentifier("access-progress")
                            .opacity(store.refreshing ? 1 : 0)
                            .accessibilityHidden(!store.refreshing)
                    } else {
                        ProgressView("Checking access…")
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(Color.ink)
                    .padding(.bottom, 16)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            if let request { await checkAccess(request) }
        }
        .clipped()
        .background(Color.page.ignoresSafeArea())
    }
}

struct PairView: View {
    @Environment(Workspace.self) private var store
    @State private var origin = ""
    @State private var confirmed = false
    @State private var code = ""
    @State private var invalid = false
    @State private var validationAttempt = 0
    @FocusState private var editingAddress: Bool
    @AccessibilityFocusState private var readingHeading: Bool
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                Page(title: "Roomwork", audience: "Private owner workspace") {
                    pairingForm
                }
                .onChange(of: confirmed) { _, reviewing in
                    editingAddress = !reviewing
                    readingHeading = reviewing
                    reader.scrollTo(reviewing ? "pair-heading" : "address-field", anchor: .top)
                }
                .onChange(of: validationAttempt) { _, _ in
                    guard invalid, phase == .active else { return }
                    reader.scrollTo("validation", anchor: .center)
                    UIAccessibility.post(notification: .announcement, argument: Failure.origin.message)
                }
                .onChange(of: store.notice) { _, message in
                    if message != nil && phase == .active { reader.scrollTo("pair-feedback", anchor: .center) }
                }
            }
        }
    }

    private var pairingForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            #if DEBUG && targetEnvironment(simulator)
            if SlowRecovery.enabled, let start = SlowRecovery.checksAtPrompt, SlowRecovery.checks > start {
                Text("Offline check observed").accessibilityIdentifier("recovery-poll-observed")
            }
            if UnpairedFixture.enabled {
                Text("Offline pairing fixture").accessibilityIdentifier("fixture")
                    .onAppear { UnpairedFixture.markVisible() }
            }
            #endif
            PMMark()
            Text(confirmed ? "Pair this phone" : "Connect to your desktop")
                .font(.title.bold()).accessibilityAddTraits(.isHeader)
                .accessibilityFocused($readingHeading).id("pair-heading")
            if let notice = store.notice {
                WarningLine(notice).accessibilityElement(children: .combine)
                    .accessibilityIdentifier("pair-notice").id("pair-feedback")
            }
            if confirmed {
                Text(verbatim: origin).font(.body.monospaced()).accessibilityIdentifier("destination")
                Text("Confirm this address on your own desktop before entering its one-time phone code. Only use synthetic test data.")
                Text("This phone gets all your private and project messages. It can create projects, share excerpts, retry and stop local work. Only desktop can invite other devices.")
                    .accessibilityIdentifier("phone-scope")
                Text("One-time phone code").font(.headline).accessibilityHidden(true)
                SecureField("One-time phone code", text: $code)
                    .textContentType(.oneTimeCode).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("invitation")
                    .disabled(store.busy)
                    .onChange(of: code) { _, value in
                        if !value.isEmpty { store.notice = nil }
                    }
                Button("Pair this phone") {
                    store.notice = nil
                    let challenge = code
                    code = ""
                    Task { await store.pair(origin: origin, code: challenge) }
                }.buttonStyle(Primary()).disabled(!code.hasText || store.busy)
                Button("Change address") { confirmed = false; code = ""; store.notice = nil }
                    .buttonStyle(TextAction()).disabled(store.busy)
                if store.busy { ProgressView("Checking code…") }
            } else {
                Text("Confirm the service’s HTTPS address on your computer. Both devices need access to the same service.")
                Text("Service address").font(.headline).accessibilityHidden(true)
                TextField("https://host.local:8766", text: $origin)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("origin")
                    .accessibilityLabel("Service address")
                    .focused($editingAddress).id("address-field")
                    .onChange(of: origin) { _, _ in invalid = false }
                if invalid {
                    WarningLine(Failure.origin.message).accessibilityElement(children: .combine)
                        .accessibilityIdentifier("address-error").id("validation")
                        #if DEBUG && targetEnvironment(simulator)
                        .accessibilityValue(Text(verbatim: UnpairedFixture.enabled ? "attempt-\(validationAttempt)" : ""))
                        #endif
                }
                Button("Review address") {
                    do { _ = try Endpoint(origin); invalid = false; confirmed = true; store.notice = nil }
                    catch {
                        invalid = true
                        validationAttempt += 1
                    }
                }.buttonStyle(Primary()).disabled(origin.isEmpty)
                Heading("What runs here")
                Text("PM coordinates starter tasks and Python proposals. This phone can check a manual replacement. Only a local desktop admin can approve one Codex attempt.")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum Route: Hashable {
    case settings, create, bots, intake(String), room(String), newTask(String), work(String, String)
    case manual(String, String, Set<Int>), proposal(String)
}

struct RootStack<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        NavigationStack {
            content()
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink(value: Route.settings) {
                            Label("Settings", systemImage: "gearshape").foregroundStyle(Color.action)
                                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                    }
                }
                .navigationDestination(for: Route.self) { route in
                    switch route {
                    case .settings: SettingsView()
                    case .create: NewRoomView()
                    case .bots: BotsView()
                    case .intake(let id): HandoffView(id: id)
                    case .room(let id): RoomView(id: id)
                    case .newTask(let id): TaskIntake(roomId: id)
                    case .work(let room, let id): GoalView(roomId: room, id: id)
                    case .manual(let intake, let room, let spans): ManualView(intakeId: intake, roomId: room, starts: spans)
                    case .proposal(let id): ProposalView(id: id)
                    }
                }
        }
    }
}

enum DeskTab: Hashable { case work, pm, rooms, personal }

struct Desk: View {
    @Environment(Workspace.self) private var store
    @State private var selectedTab = DeskTab.work
    var body: some View {
        TabView(selection: $selectedTab) {
            RootStack { WorkView(selectedTab: $selectedTab) }
                .tabItem { Label("Work", systemImage: "tray.full") }.tag(DeskTab.work)
            RootStack { PMView() }.tabItem { Label("Private PM", systemImage: "lock.shield") }.tag(DeskTab.pm)
            RootStack { RoomsView() }.tabItem { Label("Rooms", systemImage: "door.left.hand.open") }.tag(DeskTab.rooms)
            RootStack { PersonalView() }.tabItem { Label("Personal", systemImage: "checklist") }.tag(DeskTab.personal)
        }
        .tint(Color.action)
        .background(Color.page.ignoresSafeArea())
        .task(id: store.lastSync) { await store.refreshProposals() }
    }
}

struct ConnectionBar: View {
    var inline = false
    @Environment(Workspace.self) private var store
    @Environment(\.dynamicTypeSize) private var size
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            #if DEBUG && targetEnvironment(simulator)
            if PairedFixture.enabled { Text("Offline paired fixture").foregroundStyle(Color.orangeFlag) }
            #endif
            HStack(spacing: 8) {
                if store.offline {
                    Label(size.isAccessibilitySize ? "Offline" : "Offline · older data", systemImage: "wifi.slash")
                        .accessibilityLabel("Offline, showing older data").foregroundStyle(Color.orangeFlag)
                } else if size.isAccessibilitySize && !store.pending.isEmpty {
                    Text("Stop pending").foregroundStyle(Color.orangeFlag)
                } else if let date = store.lastSync {
                    if size.isAccessibilitySize {
                        Text("Synced \(date, style: .time)").foregroundStyle(Color.ivory)
                            .accessibilityLabel(Text("Local test. Synced \(date, style: .time)"))
                    } else {
                        Text("Local test · Synced \(date, style: .time)").foregroundStyle(Color.ivory)
                    }
                }
                Spacer()
                Button { Task { await store.refresh() } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly).frame(width: 44, height: 44).contentShape(Rectangle())
                }.disabled(store.refreshing).foregroundStyle(Color.mintInk)
            }
            if !store.pending.isEmpty || store.notice != nil || (store.local?.pending != nil && !store.busy)
                || store.inbox?.localOnly == false {
                HStack(alignment: .top, spacing: 8) {
                    if inline {
                        messages
                    } else {
                        ScrollView { messages }
                            .frame(maxHeight: 88)
                            .accessibilityLabel("Connection details")
                    }
                    if store.notice != nil {
                        Button { store.notice = nil } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                        }.accessibilityLabel("Dismiss message").foregroundStyle(Color.mintInk)
                    }
                }.padding(.bottom, 8)
            }
        }
        .font(.footnote.weight(.medium)).padding(.horizontal, 16).background(Color.forest, ignoresSafeAreaEdges: [])
    }

    private var messages: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !store.pending.isEmpty {
                Text("Stop pending. Work may continue until confirmed.").foregroundStyle(Color.orangeFlag)
            }
            if store.local?.pending != nil && !store.busy {
                Text("Response missing. Review the request in Work.").foregroundStyle(Color.orangeFlag)
            }
            if store.inbox?.localOnly == false {
                Text("Local runner or provider changed. New work is blocked.").foregroundStyle(Color.orangeFlag)
            }
            if let notice = store.notice {
                Label { Text(verbatim: notice) } icon: { Image(systemName: "info.circle") }
                    .foregroundStyle(Color.ivory)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ResetButton: View {
    @Environment(Workspace.self) private var store
    @State private var confirm = false
    var body: some View {
        Button(role: .destructive) {
            #if DEBUG && targetEnvironment(simulator)
            if SlowRecovery.enabled { SlowRecovery.checksAtPrompt = SlowRecovery.checks }
            #endif
            confirm = true
        } label: {
            Text("Reset this phone").foregroundStyle(Color.danger)
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.tint(Color.danger)
            .confirmationDialog("Forget this pairing?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Erase local pairing and drafts", role: .destructive) {
                    store.reset("Local pairing removed. Revoke this phone on desktop and check any unfinished work.")
                }
            } message: {
                Text("Unsent drafts and pending requests, including Stop, will be lost. This won’t revoke access or stop work on the service.")
            }
    }
}

struct SettingsView: View {
    @Environment(Workspace.self) private var store
    @State private var confirm = false
    var body: some View {
        Page(title: "Settings", audience: "Only you") {
            if let connection = store.local?.connection, let inbox = store.inbox {
                Heading("Paired service")
                Text(verbatim: connection.origin).font(.body.monospaced())
                Text(verbatim: "Device \(connection.device.deviceId)").font(.subheadline.monospaced())
                if let date = connection.device.expiresAt.instant { Text("Access expires \(date.formatted())") }
                Heading("Runner")
                Text(verbatim: inbox.runnerDetail)
                Text(inbox.runnerAvailable ? "Available" : "Unavailable")
                Heading("Model provider")
                Text(verbatim: inbox.provider)
                Text("Starter and manual checks stay local. Codex requires one separate grant from the local admin desktop. Live repository access and publishing are unavailable.")
                if let caps = store.capabilities {
                    Text(verbatim: caps.nativeDetail)
                    Text(caps.manualAvailable ? "Manual Python checks available" : "Manual Python checks unavailable")
                }
                Heading("Device access")
                Text("Manage paired devices on desktop. Revoking this phone clears saved drafts and pending requests. Work already sent may continue.")
                if !store.pending.isEmpty {
                    WarningLine("Wait for pending Stops to be confirmed before revoking. Check Work on desktop.")
                } else if store.offline {
                    WarningLine("Reconnect to revoke access. A local reset alone won’t revoke this phone.")
                } else if store.busy {
                    Text("Wait for the current request to finish before revoking access.")
                }
                Button(role: .destructive) { confirm = true } label: {
                    Text("Revoke this phone").foregroundStyle(Color.danger)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.tint(Color.danger)
                    .disabled(store.offline || store.busy || !store.pending.isEmpty)
                    .confirmationDialog("Revoke access and erase local drafts?", isPresented: $confirm, titleVisibility: .visible) {
                        Button("Revoke this phone", role: .destructive) {
                            Task { if !store.offline { await store.revoke() } }
                        }.disabled(store.offline || store.busy || !store.pending.isEmpty)
                    } message: {
                        Text("This ends access and erases local drafts and requests. Work already sent may continue.")
                    }
                ResetButton().disabled(store.busy)
            }
        }
    }
}
