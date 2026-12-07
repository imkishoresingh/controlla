import AppKit

/// Invisible agent (LSUIElement, no menu bar item). Quit it with:
///   pkill -x "RemoteScreen Helper"
/// and remove it from System Settings → General → Login Items.
@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: HostController?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.prohibited)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = HostController()
    }
}
