import AppKit
import CoreGraphics
import Foundation
import RemoteScreenKit
import ServiceManagement

/// Background helper: no windows, no menu bar item. Starts at login.
final class HostController {
    private let displays = VirtualDisplayManager()
    private var server: HostServer?

    init() {
        registerLoginItem()
        startServer()
        CGDisplayRegisterReconfigurationCallback({ _, flags, userInfo in
            guard let userInfo, flags.contains(.beginConfigurationFlag) == false else { return }
            let controller = Unmanaged<HostController>.fromOpaque(userInfo).takeUnretainedValue()
            controller.server?.displaysChanged()
        }, Unmanaged.passUnretained(self).toOpaque())

        if CommandLine.arguments.contains("--selftest-display") { selfTestDisplay() }
    }

    private func startServer() {
        do {
            let (identity, fp) = try TLSIdentityStore.loadOrCreate()
            NSLog("[Helper] certificate fingerprint \(fp)")
            let server = HostServer(identity: identity, displays: displays)
            server.requireConsoleUser = UserDefaults.standard.object(forKey: "requireConsoleUser") as? Bool ?? true
            try server.start()
            self.server = server
        } catch {
            NSLog("[Helper] failed to start: \(error.localizedDescription)")
        }
    }

    private func registerLoginItem() {
        let service = SMAppService.mainApp
        guard service.status != .enabled else { return }
        do { try service.register() } catch { NSLog("[Helper] could not register login item: \(error)") }
    }

    /// Debug aid: creates the phone display in portrait, rotates it to landscape, then removes it.
    private func selfTestDisplay() {
        func log(_ step: String) {
            guard let id = displays.displayID else { NSLog("[SelfTest] \(step): no display"); return }
            let b = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            NSLog("[SelfTest] \(step): id=\(id) points=\(Int(b.width))x\(Int(b.height)) at (\(Int(b.minX)),\(Int(b.minY))) pixels=\(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0) main=\(CGMainDisplayID()) mainBounds=\(CGDisplayBounds(CGMainDisplayID()))")
        }
        displays.configure(widthPx: 1206, heightPx: 2622, scale: 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            log("portrait")
            self.displays.configure(widthPx: 2622, heightPx: 1206, scale: 2)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                log("landscape")
                self.displays.destroy()
                NSLog("[SelfTest] done")
            }
        }
    }
}
