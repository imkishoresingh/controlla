import AVFoundation
import QuartzCore
import UIKit

/// Shows the Mac's screen, pulling a new picture at most once per screen refresh. Decoded video
/// (High Performance mode) goes to an AVSampleBufferDisplayLayer, which shows HDR pictures in HDR;
/// the classic framebuffer (CGImages) is set as plain layer contents.
final class FrameRenderer {
    /// The layer to put on screen; it keeps its two picture layers sized to itself.
    let layer: CALayer = FillingLayer()
    var source: (() -> Any?)?

    private let imageLayer = CALayer()
    private let videoLayer = AVSampleBufferDisplayLayer()
    private var link: CADisplayLink?
    private var videoFormat: CMVideoFormatDescription?

    init() {
        layer.backgroundColor = UIColor.black.cgColor
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .trilinear
        videoLayer.videoGravity = .resizeAspect
        if #available(iOS 26.0, *) {
            videoLayer.preferredDynamicRange = .high
        } else {
            videoLayer.wantsExtendedDynamicRangeContent = true
        }
        layer.addSublayer(imageLayer)
        layer.addSublayer(videoLayer)
    }

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    func reset() {
        stop()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        CATransaction.commit()
        videoLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        videoFormat = nil
    }

    @objc private func tick() {
        guard let picture = source?() else { return }
        if CFGetTypeID(picture as CFTypeRef) == CVPixelBufferGetTypeID() {
            show(picture as! CVPixelBuffer)
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.contents = picture
            CATransaction.commit()
        }
    }

    private func show(_ pixels: CVPixelBuffer) {
        if let format = videoFormat, CMVideoFormatDescriptionMatchesImageBuffer(format, imageBuffer: pixels) {
        } else {
            videoFormat = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                         formatDescriptionOut: &videoFormat)
        }
        guard let videoFormat else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                       formatDescription: videoFormat, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr, let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = videoLayer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        if imageLayer.contents != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.contents = nil
            CATransaction.commit()
        }
        renderer.enqueue(sample)
    }
}

/// Keeps its sublayers the same size as itself, without animating.
private final class FillingLayer: CALayer {
    override func layoutSublayers() {
        super.layoutSublayers()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sublayers?.forEach { $0.frame = bounds }
        CATransaction.commit()
    }
}
