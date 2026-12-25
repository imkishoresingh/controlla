import ControllaRFB
import UIKit

/// The Mac's pointer in Mirror. The Mac leaves it out of the picture and sends only its shape; the
/// phone draws it where the finger last put it, so it moves at once instead of a round trip later.
/// Main thread only.
final class RemotePointer {
    /// False while the pointer comes inside the picture (Extend), so there is nothing to draw.
    private(set) var isDrawnHere = false
    /// The Mac hides its pointer at times, for example while you type.
    private(set) var isHidden = false
    /// One point of the image for each point on the Mac.
    private(set) var image = standIn
    /// The point of the image that points.
    private(set) var hotspot = CGPoint(x: 1, y: 1)

    /// Something above changed.
    var onChange: (() -> Void)?
    /// The mouse at the Mac moved the pointer here (0…1 across the display).
    var onMove: ((CGPoint) -> Void)?

    /// Drawn until the Mac has sent a shape.
    private static let standIn = UIImage(systemName: "cursorarrow")!.withTintColor(.white, renderingMode: .alwaysOriginal)

    /// Starts over for a new session.
    func begin(drawnHere: Bool) {
        isDrawnHere = drawnHere
        isHidden = false
        image = Self.standIn
        hotspot = CGPoint(x: 1, y: 1)
        onChange?()
    }

    func apply(_ change: RFBClient.PointerChange) {
        switch change {
        case let .shape(shape):
            guard let picture = Self.picture(of: shape) else { return }
            image = picture
            hotspot = CGPoint(x: shape.hotspotX, y: shape.hotspotY)
            onChange?()
        case let .hidden(hidden):
            isHidden = hidden
            onChange?()
        case let .moved(place):
            onMove?(place)
        }
    }

    private static func picture(of shape: PointerShape) -> UIImage? {
        guard let provider = CGDataProvider(data: shape.pixels as CFData) else { return nil }
        let format = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: shape.width, height: shape.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: shape.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: format,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            .map { UIImage(cgImage: $0, scale: 1, orientation: .up) }
    }
}
