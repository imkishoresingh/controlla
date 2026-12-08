import ControllaKit
import CoreGraphics
import Foundation

/// Owns a single virtual display whose resolution follows the connected phone.
/// Must be used from the main thread.
final class VirtualDisplayManager {
    struct Geometry: Equatable {
        /// Mode size in points.
        let modeWidth: Int
        let modeHeight: Int
        let hiDPI: Bool
        /// Backing (captured) size in pixels.
        var pixelWidth: Int { modeWidth * (hiDPI ? 2 : 1) }
        var pixelHeight: Int { modeHeight * (hiDPI ? 2 : 1) }
    }

    private var display: CGVirtualDisplay?
    private var maxPixels = 0
    private(set) var geometry: Geometry?

    var displayID: CGDirectDisplayID? { display?.displayID }

    /// Computes the display mode for a phone of `widthPx × heightPx` physical pixels.
    ///  - scale 1: one Mac pixel per phone pixel (tiny UI).
    ///  - scale 2: HiDPI, ~same pixel count as the phone, UI at 2×.
    ///  - scale 3: HiDPI with a smaller point size (larger UI); stream is upscaled on the phone.
    static func geometry(widthPx: Int, heightPx: Int, scale: Int) -> Geometry {
        let w = max(widthPx, 320), h = max(heightPx, 320)
        switch scale {
        case ...1:
            return Geometry(modeWidth: w, modeHeight: h, hiDPI: false)
        case 2:
            return Geometry(modeWidth: (w + 1) / 2, modeHeight: (h + 1) / 2, hiDPI: true)
        default:
            return Geometry(modeWidth: (w + 2) / 3, modeHeight: (h + 2) / 3, hiDPI: true)
        }
    }

    /// With an arrangement, the display is an extra screen placed beside the main display.
    /// With nil, every physical display mirrors it (the phone becomes the Mac's main screen).
    private(set) var arrangement: Arrangement?

    /// Creates the display, or resizes it in place. Returns the display ID.
    @discardableResult
    func configure(widthPx: Int, heightPx: Int, scale: Int, arrangement: Arrangement? = nil) -> CGDirectDisplayID? {
        let g = Self.geometry(widthPx: widthPx, heightPx: heightPx, scale: scale)
        let needed = max(g.pixelWidth, g.pixelHeight)

        // Switching between mirroring and extending needs a fresh display.
        if display != nil, (arrangement == nil) != (self.arrangement == nil) { destroy() }

        if let display, needed <= maxPixels {
            let sideChanged = arrangement != self.arrangement
            self.arrangement = arrangement
            if g == geometry {
                if sideChanged { selectMode(g, on: display.displayID) }
                return display.displayID
            }
            if apply(g, to: display) {
                geometry = g
                selectMode(g, on: display.displayID)
                return display.displayID
            }
            NSLog("[VirtualDisplay] applySettings failed; recreating display")
        }

        destroy()
        // Allow either orientation of the same size without recreating.
        maxPixels = needed
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.setDispatchQueue(DispatchQueue.main)
        descriptor.name = "iPhone (Controlla)"
        descriptor.maxPixelsWide = UInt32(needed)
        descriptor.maxPixelsHigh = UInt32(needed)
        // Physical size assumes ~110 logical points per inch so macOS treats it like a normal panel.
        let mm = Double(max(g.modeWidth, g.modeHeight)) / 110.0 * 25.4
        descriptor.sizeInMillimeters = CGSize(width: mm, height: mm)
        descriptor.vendorID = 0x5253 // "RS"
        descriptor.productID = 0x0001
        // A fresh serial each time: macOS can keep a just-removed display around briefly, and a
        // duplicate serial makes creation fail.
        descriptor.serialNum = UInt32.random(in: 1 ... 0xFFFF)
        descriptor.terminationHandler = { _, _ in NSLog("[VirtualDisplay] terminated by the system") }

        guard let newDisplay = CGVirtualDisplay(descriptor: descriptor) else {
            NSLog("[VirtualDisplay] could not create virtual display")
            return nil
        }
        guard apply(g, to: newDisplay) else {
            NSLog("[VirtualDisplay] could not apply initial mode")
            return nil
        }
        display = newDisplay
        geometry = g
        self.arrangement = arrangement
        selectMode(g, on: newDisplay.displayID)
        if arrangement == nil { takeOverPhysicalDisplays(virtualID: newDisplay.displayID) }
        NSLog("[VirtualDisplay] created id=\(newDisplay.displayID) mode=\(g.modeWidth)x\(g.modeHeight) hiDPI=\(g.hiDPI) arrangement=\(arrangement.map { "\($0)" } ?? "mirror")")
        return newDisplay.displayID
    }

    func destroy() {
        if display != nil { NSLog("[VirtualDisplay] destroyed") }
        releasePhysicalDisplays()
        display = nil
        geometry = nil
        arrangement = nil
        maxPixels = 0
    }

    // MARK: Extended display placement

    /// Where the phone display goes: flush against the main display's chosen edge, top-aligned
    /// (or centred, above). Sized from the wanted geometry, not the current mode, which may still
    /// be the old one.
    private func targetOrigin(for id: CGDirectDisplayID, _ g: Geometry) -> CGPoint? {
        guard let arrangement else { return nil }
        let mainID = CGMainDisplayID()
        guard mainID != id else { return nil }
        let main = CGDisplayBounds(mainID)
        let w = CGFloat(g.modeWidth), h = CGFloat(g.modeHeight)
        switch arrangement {
        case .right: return CGPoint(x: main.maxX, y: main.minY)
        case .left: return CGPoint(x: main.minX - w, y: main.minY)
        case .above: return CGPoint(x: (main.minX + (main.width - w) / 2).rounded(), y: main.minY - h)
        }
    }

    // MARK: Main-screen takeover

    /// Physical displays we set to mirror the phone display, restored on `destroy()`.
    private var mirroredDisplays: [CGDirectDisplayID] = []

    /// Makes every real display mirror the phone display. The Mac's whole desktop (menu bar,
    /// Dock, windows) then runs at the phone's resolution, and the built-in panel just shows a
    /// scaled copy. If this process dies, the virtual display disappears and macOS restores the
    /// original screens by itself.
    private func takeOverPhysicalDisplays(virtualID: CGDirectDisplayID) {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        let physical = ids.prefix(Int(count)).filter {
            $0 != virtualID && CGDisplayVendorNumber($0) != 0x5253 && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay
        }
        guard !physical.isEmpty else { return }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        for id in physical {
            CGConfigureDisplayMirrorOfDisplay(config, id, virtualID)
        }
        let err = CGCompleteDisplayConfiguration(config, .forSession)
        if err == .success {
            mirroredDisplays = physical
            NSLog("[VirtualDisplay] main screen now mirrors the phone display (\(physical))")
        } else {
            NSLog("[VirtualDisplay] could not mirror displays: \(err)")
        }
    }

    private func releasePhysicalDisplays() {
        guard !mirroredDisplays.isEmpty else { return }
        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success, let config {
            for id in mirroredDisplays {
                CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
            }
            CGCompleteDisplayConfiguration(config, .forSession)
        }
        mirroredDisplays = []
    }

    /// macOS sometimes picks the low-resolution twin of a HiDPI mode; select the exact one we want.
    /// A new display may not list its modes immediately, so this retries a few times.
    ///
    /// When extending, the mode and the position go in one configuration: moving the display in a
    /// separate step makes macOS fall back to a low-resolution 1× mode, which got text sizes
    /// backwards. The result is checked again afterwards, and re-applied while it hasn't stuck.
    private func selectMode(_ g: Geometry, on id: CGDirectDisplayID, attempt: Int = 0) {
        guard geometry == g, displayID == id else { return } // superseded
        let current = CGDisplayCopyDisplayMode(id)
        let modeOK = current.map { $0.width == g.modeWidth && $0.height == g.modeHeight && $0.pixelWidth == g.pixelWidth } ?? false
        let origin = targetOrigin(for: id, g)
        let placed = origin.map { CGDisplayBounds(id).origin == $0 } ?? true
        // A position macOS nudged (to avoid an overlap) is accepted once the mode is right.
        if modeOK && (placed || attempt > 0) { return }

        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
        let wanted = modeOK ? nil : modes.first(where: { $0.width == g.modeWidth && $0.height == g.modeHeight && $0.pixelWidth == g.pixelWidth })
        if wanted != nil || origin != nil {
            var config: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config) == .success, let config {
                if let wanted { CGConfigureDisplayWithDisplayMode(config, id, wanted, nil) }
                if let origin { CGConfigureDisplayOrigin(config, id, Int32(origin.x), Int32(origin.y)) }
                let err = CGCompleteDisplayConfiguration(config, .forSession)
                if err != .success { NSLog("[VirtualDisplay] could not apply mode/position: \(err)") }
            }
        }
        guard attempt < 8 else {
            let listed = modes.map { "\($0.width)x\($0.height)(\($0.pixelWidth)px)" }.joined(separator: ", ")
            NSLog("[VirtualDisplay] wanted \(g.modeWidth)x\(g.modeHeight)@\(g.pixelWidth)px; available: \(listed)")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.selectMode(g, on: id, attempt: attempt + 1)
        }
    }

    private func apply(_ g: Geometry, to display: CGVirtualDisplay) -> Bool {
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = g.hiDPI ? 1 : 0
        settings.modes = [
            CGVirtualDisplayMode(width: UInt32(g.modeWidth), height: UInt32(g.modeHeight), refreshRate: 60),
        ]
        return display.apply(settings)
    }
}
