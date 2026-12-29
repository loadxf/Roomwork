import SwiftUI

@main
@MainActor
struct RoomworkApp: App {
    @State private var store: Workspace = {
        #if DEBUG && targetEnvironment(simulator)
        if UnpairedFixture.enabled {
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
                    } else if store.inbox != nil {
                        Desk()
                    } else {
                        PairView()
                    }
                }
                .environment(store)
                .tint(Color.action)
                .privacySensitive()
                .accessibilityHidden(phase != .active)
                if phase != .active {
                    Color.forest.ignoresSafeArea()
                    Label("Roomwork locked", systemImage: "lock.fill").foregroundStyle(Color.ivory)
                }
            }
            .onChange(of: phase) { _, value in
                if value == .background { store.sleep() }
            }
            .task(id: phase) {
                guard phase == .active else { return }
                if store.locked { await store.wake() }
                else if store.inbox != nil { await store.refresh() }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    if store.local != nil && !store.vaultFailure { await store.refresh() }
                }
            }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
private struct UnpairedFixture: Vault, Transport {
    static var enabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-OfflinePairingFixture")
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
    var body: some View {
        NavigationStack {
            Page(title: "Roomwork", audience: "Locked until access is confirmed") {
                if store.refreshing || store.notice == nil {
                    ProgressView("Checking access…")
                } else {
                    WarningLine(store.notice ?? "Check access on desktop.")
                    Text("If a Stop is pending, check Work on desktop. This phone can’t confirm termination while disconnected.")
                    Button("Check access again") { Task { await store.wake() } }.buttonStyle(Primary())
                    ResetButton()
                }
            }
        }
    }
}

struct PairView: View {
    @Environment(Workspace.self) private var store
    @State private var origin = ""
    @State private var confirmed = false
    @State private var code = ""
    @State private var invalid = false

    var body: some View {
        NavigationStack {
            Page(title: "Roomwork", audience: "Private owner workspace") {
                pairingForm
            }
        }
    }

    private var pairingForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            #if DEBUG && targetEnvironment(simulator)
            if UnpairedFixture.enabled {
                Text("Offline pairing fixture").accessibilityIdentifier("fixture")
            }
            #endif
            PMMark()
            Text(confirmed ? "Pair this phone" : "Connect to your desktop")
                .font(.title.bold()).accessibilityAddTraits(.isHeader)
            if let notice = store.notice { WarningLine(notice) }
            if confirmed {
                Text(verbatim: origin).font(.body.monospaced()).accessibilityIdentifier("destination")
                Text("Confirm this address on your own desktop before entering its one-time phone code. Only use synthetic test data.")
                Text("This phone gets all your private and project messages. It can create projects, share excerpts, retry and stop local work. Only desktop can invite other devices.")
                SecureField("One-time phone code", text: $code)
                    .textContentType(.oneTimeCode).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("invitation")
                Button("Pair this phone") {
                    let challenge = code
                    code = ""
                    Task { await store.pair(origin: origin, code: challenge) }
                }.buttonStyle(Primary()).disabled(!code.hasText || store.busy)
                Button("Change address") { confirmed = false; code = ""; store.notice = nil }
                    .disabled(store.busy).frame(minHeight: 44)
                if store.busy { ProgressView("Checking code…") }
            } else {
                Text("Confirm the service’s HTTPS address on your computer. Both devices need access to the same service.")
                TextField("https://host.local:8766", text: $origin)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("origin")
                    .accessibilityLabel("Service address")
                if invalid {
                    WarningLine(Failure.origin.message).accessibilityElement(children: .combine)
                        .accessibilityIdentifier("address-error")
                }
                Button("Review address") {
                    do { _ = try Endpoint(origin); invalid = false; confirmed = true; store.notice = nil }
                    catch { invalid = true }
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
                            Label("Settings", systemImage: "gearshape").foregroundStyle(Color.mintInk)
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

struct Desk: View {
    @Environment(Workspace.self) private var store
    var body: some View {
        VStack(spacing: 0) {
            ConnectionBar()
            TabView {
                RootStack { WorkView() }.tabItem { Label("Work", systemImage: "tray.full") }
                RootStack { PMView() }.tabItem { Label("Private PM", systemImage: "lock.bubble") }
                RootStack { RoomsView() }.tabItem { Label("Rooms", systemImage: "door.left.hand.open") }
                RootStack { PersonalView() }.tabItem { Label("Personal", systemImage: "checklist") }
            }
        }
        .background(Color.forest.ignoresSafeArea())
        .task(id: store.lastSync) { await store.refreshProposals() }
        .onChange(of: store.notice) { _, message in
            if let message { UIAccessibility.post(notification: .announcement, argument: message) }
        }
    }
}

struct ConnectionBar: View {
    @Environment(Workspace.self) private var store
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if store.offline {
                    Label("Offline. Showing older data.", systemImage: "wifi.slash").foregroundStyle(Color.orangeFlag)
                } else if let date = store.lastSync {
                    Text("Local test · Synced \(date, style: .time)").foregroundStyle(Color.ivory)
                }
                Spacer()
                Button { Task { await store.refresh() } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly).frame(width: 44, height: 44)
                }.disabled(store.refreshing).foregroundStyle(Color.mintInk)
            }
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
                HStack {
                    Text(verbatim: notice).foregroundStyle(Color.ivory)
                    Button { store.notice = nil } label: {
                        Label("Dismiss message", systemImage: "xmark").labelStyle(.iconOnly).frame(width: 44, height: 44)
                    }.foregroundStyle(Color.mintInk)
                }.padding(.bottom, 8)
            }
        }
        .font(.footnote.weight(.medium)).padding(.horizontal, 16).background(Color.forest)
    }
}

struct ResetButton: View {
    @Environment(Workspace.self) private var store
    @State private var confirm = false
    var body: some View {
        Button("Reset this phone", role: .destructive) { confirm = true }.frame(minHeight: 44)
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
                Button("Revoke this phone", role: .destructive) { confirm = true }.frame(minHeight: 44)
                    .disabled(store.offline || store.busy || !store.pending.isEmpty)
                    .confirmationDialog("Revoke access and erase local drafts?", isPresented: $confirm, titleVisibility: .visible) {
                        Button("Revoke this phone", role: .destructive) { Task { await store.revoke() } }
                    }
                ResetButton().disabled(store.busy)
            }
        }
    }
}
