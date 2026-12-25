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
            case .active:
                browser.restart()
                connection.enterForeground()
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
    @State private var showAwayHelp = false
    @State private var address = ""
    /// The Mac whose internet address is being edited.
    @State private var editingRemote: HostEntry?
    @State private var remoteAddress = ""
    @State private var showPublicWarning = false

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
                            .contextMenu { remoteMenu(host) }
                    }
                } header: {
                    Text("On This Network")
                } footer: {
                    if let e = browser.error { Text(e).foregroundStyle(.red) }
                    else { Text("Turn on Screen Sharing in System Settings › General › Sharing on your Mac. Touch and hold a Mac to set its internet address for use away from home.") }
                }

                if !browser.away.isEmpty {
                    Section {
                        ForEach(browser.away) { host in
                            hostRow(host)
                                .contextMenu { remoteMenu(host) }
                                .swipeActions {
                                    Button("Remove", role: .destructive) { browser.setRemoteAddress("", for: host) }
                                }
                        }
                    } header: {
                        Text("Away from Home")
                    } footer: {
                        Text("Reached over the internet through Tailscale or your VPN.")
                    }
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
            .safeAreaInset(edge: .bottom) {
                Button("Using Controlla away from home?") { showAwayHelp = true }
                    .font(.footnote)
                    .buttonStyle(.borderless)
                    .padding(.vertical, 8)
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
            .sheet(isPresented: $showAwayHelp) { AwayHelpView() }
            .alert("Add Mac by Address", isPresented: $showAdd) {
                TextField("mac.local or my-mac.tailnet.ts.net", text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("Add") {
                    warnIfPublic(address)
                    browser.addManual(address: address)
                    address = ""
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(verbatim: "Port \(HostBrowser.defaultPort) is used unless you add :port.")
            }
            .alert("Internet Address", isPresented: remoteEditBinding, presenting: editingRemote) { host in
                TextField("my-mac.tailnet.ts.net", text: $remoteAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("Save") {
                    warnIfPublic(remoteAddress)
                    browser.setRemoteAddress(remoteAddress, for: host)
                }
                Button("Cancel", role: .cancel) {}
            } message: { host in
                Text("The address of \(host.name) on Tailscale or your VPN, used when it isn't on the same network as this iPhone. Leave empty to remove.")
            }
            .alert("Public Internet Address", isPresented: $showPublicWarning) {
                Button("OK", role: .cancel) {}
                Button("How to Connect Safely") { showAwayHelp = true }
            } message: {
                Text("This address can be reached by anyone on the internet. Opening Screen Sharing to the internet through your router is unsafe. Use Tailscale or another VPN instead.")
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
                    if host.isRemote, let address = host.remoteAddress {
                        Label(address, systemImage: "globe").font(.caption).foregroundStyle(.secondary)
                    } else if host.remoteAddress != nil {
                        Label("Internet address set", systemImage: "globe").font(.caption).foregroundStyle(.secondary)
                    }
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

    @ViewBuilder private func remoteMenu(_ host: HostEntry) -> some View {
        Button {
            remoteAddress = host.remoteAddress ?? ""
            editingRemote = host
        } label: {
            Label(host.remoteAddress == nil ? "Set Internet Address…" : "Edit Internet Address…", systemImage: "globe")
        }
        if host.remoteAddress != nil {
            Button(role: .destructive) { browser.setRemoteAddress("", for: host) } label: {
                Label("Remove Internet Address", systemImage: "trash")
            }
        }
    }

    /// Warns once the alert that took the address has gone (two alerts can't show at once).
    private func warnIfPublic(_ address: String) {
        guard HostBrowser.isPublicIP(address) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showPublicWarning = true }
    }

    private var remoteEditBinding: Binding<Bool> {
        Binding(get: { editingRemote != nil }, set: { if !$0 { editingRemote = nil } })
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
    // The options button sits in a fixed corner, chosen under More › Menu Position.
    @AppStorage("menuPosition") private var menuPosition: MenuPosition = .bottomRight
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
                        Text(connection.isRemoteSession ? "Over the internet" : "On this network")
                    }
                }
                .font(.caption.monospaced())
                .padding(8)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.white)
                // Keep the stats out of the menu button's way when it sits top left.
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: menuPosition == .topLeft ? .topTrailing : .topLeading)
                .padding(.top, 50).padding(.horizontal, 12)
                .allowsHitTesting(false)
            }

            controlMenu
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: menuPosition.alignment)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showSettings) { SettingsView() }
        .onChange(of: mode) { _, m in UserDefaults.standard.set(m.rawValue, forKey: "inputMode") }
        // Off is only offered while extended: back in Mirror, touches control the Mac again.
        .onChange(of: connection.activeMode, initial: true) { _, m in
            if m != .extend, mode == .off { mode = .direct }
        }
    }

    private var isExtended: Bool { connection.activeMode == .extend }

    private var controlMenu: some View {
        Menu {
            Button { commands.toggleKeyboard?() } label: { Label("Keyboard", systemImage: "keyboard") }
            Button { commands.resetZoom?() } label: { Label("Reset Zoom", systemImage: "arrow.down.right.and.arrow.up.left") }
            Divider()
            Menu {
                ForEach(ConnectionManager.shortcutGroups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.items) { item in
                            Button { connection.sendShortcut(item) } label: { Label(item.name, systemImage: item.symbol) }
                        }
                    }
                }
            } label: {
                Label("Shortcuts", systemImage: "command")
            }
            Menu {
                Picker("Display", selection: $connection.displayMode) {
                    Label("Mirror", systemImage: "display").tag(ConnectionManager.DisplayMode.mirror)
                    Label("Extend", systemImage: "rectangle.split.2x1").tag(ConnectionManager.DisplayMode.extend)
                }
                .pickerStyle(.inline)
                if isExtended {
                    Picker(selection: $connection.extendSide) {
                        Label("Left of Mac", systemImage: "arrow.left").tag(Arrangement.left)
                        Label("Right of Mac", systemImage: "arrow.right").tag(Arrangement.right)
                        Label("Above Mac", systemImage: "arrow.up").tag(Arrangement.above)
                    } label: {
                        Label("Side", systemImage: "rectangle.on.rectangle")
                    }
                    .pickerStyle(.menu)
                }
                Picker(selection: $connection.textScale) {
                    ForEach(ConnectionManager.textScales, id: \.value) { option in
                        Text(option.label).tag(option.value)
                    }
                } label: {
                    Label("Text Size", systemImage: "textformat.size")
                }
                .pickerStyle(.menu)
            } label: {
                Label("Display", systemImage: isExtended ? "rectangle.split.2x1" : "display")
            }
            Menu {
                Picker("Input", selection: $mode) {
                    Label("Direct Touch", systemImage: "hand.point.up.left").tag(InputMode.direct)
                    Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(InputMode.trackpad)
                    if isExtended {
                        Label("Off", systemImage: "hand.raised.slash").tag(InputMode.off)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Input", systemImage: "hand.point.up.left")
            }
            Menu {
                Toggle(isOn: $showStats) { Label("Show Stats", systemImage: "speedometer") }
                Picker(selection: $menuPosition) {
                    ForEach(MenuPosition.allCases) { p in
                        Label(p.title, systemImage: p.symbol).tag(p)
                    }
                } label: {
                    Label("Menu Position", systemImage: "rectangle.portrait.and.arrow.forward")
                }
                .pickerStyle(.menu)
                Button { showSettings = true } label: { Label("Settings…", systemImage: "gearshape") }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            Divider()
            Button(role: .destructive) { connection.disconnect() } label: { Label("Disconnect", systemImage: "xmark.circle") }
        } label: {
            Image(systemName: mode == .direct ? "hand.point.up.left.fill"
                  : mode == .trackpad ? "rectangle.and.hand.point.up.left.fill" : "hand.raised.slash.fill")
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

// MARK: - Away from home

/// How to reach the Mac over the internet: both devices on Tailscale (or another VPN).
struct AwayHelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Controlla reaches your Mac over the internet through a private network such as Tailscale. Nothing else has to be installed on the Mac, and Screen Sharing is never opened to the internet.")
                }
                Section("Set Up") {
                    step(1, "Install Tailscale on the Mac and on this iPhone, and sign in to the same account on both.")
                    step(2, "On the Mac, turn on Prevent automatic sleeping in System Settings › Energy. A sleeping Mac can't be woken over the internet.")
                    step(3, "While at home, touch and hold your Mac in the list and choose Set Internet Address. Enter its Tailscale name (like my-mac.tailnet-1234.ts.net) or its 100.x.x.x address.")
                    step(4, "Away from home, turn Tailscale on and tap your Mac under Away from Home. At home it connects over Wi-Fi as usual, with the same saved login.")
                }
                Section {
                    Text("Don't forward port 5900 on your router: that would let anyone on the internet try to log in to your Mac.")
                } header: {
                    Text("Keep It Safe")
                }
            }
            .navigationTitle("Away from Home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(n)").font(.headline).foregroundStyle(.tint)
            Text(text)
        }
    }
}

/// Which corner of the screen the options button sits in.
enum MenuPosition: String, CaseIterable, Identifiable {
    case topLeft, topRight, bottomLeft, bottomRight
    var id: String { rawValue }

    var title: String {
        switch self {
        case .topLeft: "Top Left"
        case .topRight: "Top Right"
        case .bottomLeft: "Bottom Left"
        case .bottomRight: "Bottom Right"
        }
    }

    var symbol: String {
        switch self {
        case .topLeft: "arrow.up.left"
        case .topRight: "arrow.up.right"
        case .bottomLeft: "arrow.down.left"
        case .bottomRight: "arrow.down.right"
        }
    }

    var alignment: Alignment {
        switch self {
        case .topLeft: .topLeading
        case .topRight: .topTrailing
        case .bottomLeft: .bottomLeading
        case .bottomRight: .bottomTrailing
        }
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
        view.remotePointer = connection.pointer
        commands.toggleKeyboard = { [weak view] in view?.toggleKeyboard() }
        commands.resetZoom = { [weak view] in view?.resetZoom() }
        return view
    }

    func updateUIView(_ view: RemoteDisplayView, context: Context) {
        if view.mode != mode { view.mode = mode }
        view.videoSize = connection.videoSize
    }
}

// MARK: - Previews

#Preview("Mac list") {
    HostListView()
        .environmentObject(HostBrowser())
        .environmentObject(ConnectionManager())
}

#Preview("Away from home") {
    AwayHelpView()
}

#Preview("Settings") {
    SettingsView()
        .environmentObject(ConnectionManager())
}
