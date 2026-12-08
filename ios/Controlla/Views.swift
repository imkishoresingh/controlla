import ControllaKit
import SwiftUI

@main
struct ControllaApp: App {
    @StateObject private var browser = HostBrowser()
    @StateObject private var connection = ConnectionManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environmentObject(browser)
                .environmentObject(connection)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: connection.enterBackground()
            case .active: connection.enterForeground()
            default: break
            }
        }
    }
}

// MARK: - Host list

struct HostListView: View {
    @EnvironmentObject var browser: HostBrowser
    @EnvironmentObject var connection: ConnectionManager
    @State private var showAdd = false
    @State private var showSettings = false
    @State private var address = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if browser.discovered.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Looking for Macs with Screen Sharing on…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(browser.discovered) { host in
                        hostRow(host)
                    }
                } header: {
                    Text("On This Network")
                } footer: {
                    if let e = browser.error { Text(e).foregroundStyle(.red) }
                    else { Text("Turn on Screen Sharing in System Settings › General › Sharing on your Mac.") }
                }

                if !browser.manual.isEmpty {
                    Section("Added Manually") {
                        ForEach(browser.manual) { host in
                            hostRow(host)
                                .swipeActions { Button("Remove", role: .destructive) { browser.removeManual(host) } }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background { LogoBackground() }
            .navigationTitle("Controlla")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAdd = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .alert("Add Mac by Address", isPresented: $showAdd) {
                TextField("192.168.1.20 or mac.local", text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Add") { browser.addManual(address: address); address = "" }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(verbatim: "Port \(HostBrowser.defaultPort) is used unless you add :port.")
            }
            .onAppear { browser.start() }
        }
        .sheet(isPresented: sheetBinding) { ConnectSheet() }
        .fullScreenCover(isPresented: remoteBinding) { ControllaView() }
    }

    private func hostRow(_ host: HostEntry) -> some View {
        Button {
            connection.connect(to: host)
        } label: {
            HStack {
                Image(systemName: "desktopcomputer").font(.title2).frame(width: 36)
                VStack(alignment: .leading) {
                    Text(host.name).foregroundStyle(.primary)
                    if CredentialStore.load(for: host.id) != nil {
                        Label("Login saved", systemImage: "key.fill").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if connection.host == host, connection.phase == .authenticating {
                    ProgressView()
                }
            }
        }
    }

    private var sheetBinding: Binding<Bool> {
        Binding(get: {
            switch connection.phase {
            case .authenticating: return !connection.isSwitching
            case .login, .failed: return true
            default: return false
            }
        }, set: { shown in
            if !shown, connection.phase != .connected, !connection.isSwitching { connection.disconnect() }
        })
    }

    /// Stays up while switching between Mirror and Extend, so the screen doesn't flicker away.
    private var remoteBinding: Binding<Bool> {
        Binding(get: { connection.phase == .connected || connection.isSwitching },
                set: { if !$0, !connection.isSwitching { connection.disconnect() } })
    }
}

// MARK: - Trust / login sheet

struct ConnectSheet: View {
    @EnvironmentObject var connection: ConnectionManager
    @State private var username = ""
    @State private var password = ""
    @State private var remember = true
    @FocusState private var focus: Field?
    enum Field { case user, pass }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(connection.hostName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { connection.disconnect() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(connection.phase == .authenticating)
    }

    @ViewBuilder private var content: some View {
        switch connection.phase {
        case let .login(error):
            loginForm(error: error, busy: false)

        case .authenticating:
            loginForm(error: nil, busy: true)

        case let .failed(reason):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                Text(reason).multilineTextAlignment(.center)
                Button("Try Again") { if let host = connection.host { connection.connect(to: host) } }
                    .buttonStyle(.borderedProminent)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        default:
            EmptyView()
        }
    }

    private func loginForm(error: String?, busy: Bool) -> some View {
        Form {
            Section {
                TextField("Mac username", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .user)
                    .submitLabel(.next)
                    .onSubmit { focus = .pass }
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .pass)
                    .submitLabel(.go)
                    .onSubmit(submit)
                Toggle("Remember on this iPhone", isOn: $remember)
            } header: {
                Text("Log in to \(connection.hostName)")
            } footer: {
                if let error { Text(error).foregroundStyle(.red) }
                else { Text("Use the account name and password you log in to the Mac with. The account must be allowed in Screen Sharing's settings.") }
            }
            Section {
                Button(action: submit) {
                    HStack {
                        Text("Connect")
                        if busy { Spacer(); ProgressView() }
                    }
                }
                .disabled(busy || username.isEmpty || password.isEmpty)
            }
        }
        .disabled(busy)
        .onAppear {
            if username.isEmpty { username = connection.savedUsername ?? "" }
            focus = username.isEmpty ? .user : .pass
        }
    }

    private func submit() {
        guard !username.isEmpty, !password.isEmpty else { return }
        connection.login(username: username, password: password, remember: remember)
        password = ""
    }
}

// MARK: - Remote screen

struct ControllaView: View {
    @EnvironmentObject var connection: ConnectionManager
    @State private var mode: InputMode = InputMode(rawValue: UserDefaults.standard.string(forKey: "inputMode") ?? "") ?? .direct
    @AppStorage("showStats") private var showStats = false
    @State private var showSettings = false
    // The options button stays where it was last dragged.
    @AppStorage("handleOffsetX") private var handleX: Double = 0
    @AppStorage("handleOffsetY") private var handleY: Double = 0
    @State private var dragStart: CGSize?
    private var handleOffset: CGSize { CGSize(width: handleX, height: handleY) }
    @State private var commands = RemoteCommands()

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RemoteDisplayRepresentable(mode: mode, commands: commands)
                .ignoresSafeArea()

            if showStats || !connection.hasPicture || connection.notice != nil {
                VStack(alignment: .leading, spacing: 4) {
                    if connection.isSwitching {
                        Text(connection.displayMode == .extend ? "Switching to Extend…" : "Switching to Mirror…")
                    } else if !connection.hasPicture {
                        Text("Waiting for the Mac's screen…")
                    }
                    if let n = connection.notice { Text(n) }
                    if showStats {
                        Text(verbatim: "Mac display \(Int(connection.videoSize.width))×\(Int(connection.videoSize.height))")
                        Text(connection.activeMode == .extend ? "Extended display" : "Mirroring")
                    }
                }
                .font(.caption.monospaced())
                .padding(8)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 50).padding(.leading, 12)
                .allowsHitTesting(false)
            }

            controlMenu
                .offset(handleOffset)
                .padding(20)
                .gesture(DragGesture()
                    .onChanged { v in
                        let start = dragStart ?? handleOffset
                        dragStart = start
                        handleX = start.width + v.translation.width
                        handleY = start.height + v.translation.height
                    }
                    .onEnded { _ in dragStart = nil })
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showSettings) { SettingsView() }
        .onChange(of: mode) { _, m in UserDefaults.standard.set(m.rawValue, forKey: "inputMode") }
    }

    private var controlMenu: some View {
        Menu {
            Picker("Display", selection: $connection.displayMode) {
                Label("Mirror", systemImage: "display").tag(ConnectionManager.DisplayMode.mirror)
                Label("Extend", systemImage: "rectangle.split.2x1").tag(ConnectionManager.DisplayMode.extend)
            }
            if connection.displayMode == .extend {
                Picker("Side", selection: $connection.extendSide) {
                    Label("Left of Mac", systemImage: "arrow.left").tag(Arrangement.left)
                    Label("Right of Mac", systemImage: "arrow.right").tag(Arrangement.right)
                    Label("Above Mac", systemImage: "arrow.up").tag(Arrangement.above)
                }
                .pickerStyle(.menu)
            }
            Divider()
            Picker("Input", selection: $mode) {
                Label("Direct Touch", systemImage: "hand.point.up.left").tag(InputMode.direct)
                Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(InputMode.trackpad)
            }
            Button { commands.toggleKeyboard?() } label: { Label("Keyboard", systemImage: "keyboard") }
            Button { commands.resetZoom?() } label: { Label("Reset Zoom", systemImage: "arrow.down.right.and.arrow.up.left") }
            Picker("Text Size", selection: $connection.textScale) {
                ForEach(ConnectionManager.textScales, id: \.value) { option in
                    Text(option.label).tag(option.value)
                }
            }
            Toggle(isOn: $showStats) { Label("Show Stats", systemImage: "speedometer") }
            Button { showSettings = true } label: { Label("Settings…", systemImage: "gearshape") }
            Divider()
            Button(role: .destructive) { connection.disconnect() } label: { Label("Disconnect", systemImage: "xmark.circle") }
        } label: {
            Image(systemName: mode == .direct ? "hand.point.up.left.fill" : "rectangle.and.hand.point.up.left.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.45), in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.4), lineWidth: 1))
        }
    }
}

// MARK: - Background

/// The Controlla mark, huge and faint, behind the app's screens.
struct LogoBackground: View {
    var body: some View {
        GeometryReader { geo in
            let side = max(geo.size.width, geo.size.height) * 0.9
            Image("Logo")
                .resizable()
                .scaledToFit()
                .frame(width: side, height: side)
                .rotationEffect(.degrees(35))
                .opacity(0.08)
                .position(x: geo.size.width * 0.9, y: geo.size.height * 0.56)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var connection: ConnectionManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("HDR", isOn: $connection.hdrEnabled)
                        .disabled(!connection.hdrSupported)
                } footer: {
                    if !connection.hdrSupported {
                        Text("This iPhone's screen can't show HDR.")
                    } else if RFBClient.hevcUnavailable {
                        Text("This iPhone couldn't decode the Mac's HDR video, so the standard picture is used.")
                    } else {
                        Text("The Mac renders its screen in HDR and sends it as 10-bit HEVC. Turn off to save battery and bandwidth.")
                    }
                }
                Section {
                    Toggle("Play Mac Sound", isOn: $connection.soundEnabled)
                } footer: {
                    Text("Plays what the Mac is playing through this iPhone.")
                }
                Section("Display") {
                    Picker("Text Size", selection: $connection.textScale) {
                        ForEach(ConnectionManager.textScales, id: \.value) { option in
                            Text(option.label).tag(option.value)
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Lets SwiftUI buttons call into the UIKit view.
final class RemoteCommands {
    var toggleKeyboard: (() -> Void)?
    var resetZoom: (() -> Void)?
}

struct RemoteDisplayRepresentable: UIViewRepresentable {
    @EnvironmentObject var connection: ConnectionManager
    let mode: InputMode
    let commands: RemoteCommands

    func makeUIView(context: Context) -> RemoteDisplayView {
        let view = RemoteDisplayView(layer: connection.renderer.layer)
        let connection = self.connection
        view.send = { [weak connection] m in connection?.send(m) }
        view.onSizeChange = { [weak connection] size in connection?.viewSizeChanged(size) }
        commands.toggleKeyboard = { [weak view] in view?.toggleKeyboard() }
        commands.resetZoom = { [weak view] in view?.resetZoom() }
        return view
    }

    func updateUIView(_ view: RemoteDisplayView, context: Context) {
        if view.mode != mode { view.mode = mode }
        view.videoSize = connection.videoSize
    }
}
