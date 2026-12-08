import ControllaKit
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// Captures one display with ScreenCaptureKit, encodes it as low-latency H.264 and hands the
/// result to `send` as `videoConfig` / `videoFrame` messages.
final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    /// Delivers messages for the phone. Called on the streamer's own queue.
    private let send: (Message) -> Void
    /// False while the network is backed up; non-key frames are skipped until it drains.
    private let canSendFrame: () -> Bool

    private let queue = DispatchQueue(label: "rs.helper.stream", qos: .userInteractive)
    private var stream: SCStream?
    private var streamDisplayID: CGDirectDisplayID?
    private var encoder: VideoEncoder?
    private var size: (width: Int, height: Int) = (0, 0)
    private var generation = 0
    private var stopped = true

    init(send: @escaping (Message) -> Void, canSendFrame: @escaping () -> Bool) {
        self.send = send
        self.canSendFrame = canSendFrame
    }

    /// Starts capturing `displayID` at `width × height` pixels, or adjusts a running capture.
    func start(displayID: CGDirectDisplayID, width: Int, height: Int) {
        queue.async {
            self.stopped = false
            self.generation += 1
            let generation = self.generation
            self.size = (width, height)
            self.encoder = VideoEncoder(width: width, height: height, send: self.send)

            if let stream = self.stream, self.streamDisplayID == displayID {
                stream.updateConfiguration(self.configuration()) { error in
                    if let error { NSLog("[Stream] could not resize capture: \(error.localizedDescription)") }
                }
                return
            }
            self.stopStream()
            self.findDisplay(displayID, generation: generation, attempt: 0)
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.generation += 1
            self.stopStream()
            self.encoder = nil
        }
    }

    func requestKeyframe() {
        queue.async { self.encoder?.forceKeyframe() }
    }

    // MARK: Capture

    /// A display created a moment ago can take a little while to appear in the shareable list.
    private func findDisplay(_ id: CGDirectDisplayID, generation: Int, attempt: Int) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            self.queue.async {
                guard generation == self.generation, !self.stopped else { return }
                if let error {
                    NSLog("[Stream] no shareable content: \(error.localizedDescription)")
                    self.send(.notice("Allow Controlla Helper in System Settings › Privacy & Security › Screen & System Audio Recording, then reconnect."))
                    return
                }
                guard let display = content?.displays.first(where: { $0.displayID == id }) else {
                    if attempt < 15 {
                        self.queue.asyncAfter(deadline: .now() + 0.2) { self.findDisplay(id, generation: generation, attempt: attempt + 1) }
                    } else {
                        NSLog("[Stream] display \(id) never became shareable")
                        self.send(.notice("The Mac could not capture the phone display."))
                    }
                    return
                }
                self.startStream(display)
            }
        }
    }

    private func configuration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true
        config.queueDepth = 3
        config.colorSpaceName = CGColorSpace.sRGB
        return config
    }

    private func startStream(_ display: SCDisplay) {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: configuration(), delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            NSLog("[Stream] could not add output: \(error.localizedDescription)")
            return
        }
        self.stream = stream
        streamDisplayID = display.displayID
        stream.startCapture { error in
            if let error {
                NSLog("[Stream] could not start capture: \(error.localizedDescription)")
                self.send(.notice("Allow Controlla Helper in System Settings › Privacy & Security › Screen & System Audio Recording, then reconnect."))
            } else {
                NSLog("[Stream] capturing display \(display.displayID) at \(self.size.width)x\(self.size.height)")
            }
        }
    }

    private func stopStream() {
        stream?.stopCapture { _ in }
        stream = nil
        streamDisplayID = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, stream === self.stream, let encoder, sampleBuffer.isValid else { return }
        // Only complete frames carry a new picture; idle and blank frames are skipped.
        guard let infos = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = infos.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // The display may still be switching size: wait for frames that match the encoder.
        guard CVPixelBufferGetWidth(pixels) == encoder.width, CVPixelBufferGetHeight(pixels) == encoder.height else { return }
        if !canSendFrame() && !encoder.keyframePending { return }
        encoder.encode(pixels, pts: sampleBuffer.presentationTimeStamp)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            guard stream === self.stream else { return }
            NSLog("[Stream] stopped: \(error.localizedDescription)")
            self.stream = nil
            self.streamDisplayID = nil
        }
    }
}

/// Real-time H.264 encoder. Used only from the streamer's queue.
final class VideoEncoder {
    let width: Int
    let height: Int
    private(set) var keyframePending = true
    private var session: VTCompressionSession?
    private var lastFormat: CMFormatDescription?
    private let send: (Message) -> Void

    init?(width: Int, height: Int, send: @escaping (Message) -> Void) {
        self.width = width
        self.height = height
        self.send = send

        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue] as CFDictionary
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: spec,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else {
            NSLog("[Encoder] could not create H.264 encoder: \(status)")
            return nil
        }
        // About 0.1 bit per pixel per frame at 60 fps, kept between 8 and 40 Mbit/s.
        let bitrate = min(max(Double(width * height) * 60 * 0.1, 8_000_000), 40_000_000)
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: Int(bitrate),
            kVTCompressionPropertyKey_ExpectedFrameRate: 60,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2,
        ]
        for (key, value) in props {
            let err = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if err != noErr { NSLog("[Encoder] could not set \(key): \(err)") }
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    func forceKeyframe() { keyframePending = true }

    func encode(_ pixels: CVPixelBuffer, pts: CMTime) {
        guard let session else { return }
        let props = keyframePending ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        keyframePending = false
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: pts,
                                                     duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self, status == noErr, let sample else { return }
            self.output(sample)
        }
        if status != noErr {
            NSLog("[Encoder] encode failed: \(status)")
            keyframePending = true
        }
    }

    private func output(_ sample: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sample), let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)

        if keyframe, lastFormat == nil || !CMFormatDescriptionEqual(format, otherFormatDescription: lastFormat) {
            guard let sets = Self.parameterSets(format) else { return }
            send(.videoConfig(width: UInt32(width), height: UInt32(height), codec: .h264, parameterSets: sets))
            lastFormat = format
        }
        guard lastFormat != nil else { return } // nothing decodable before the first keyframe

        // VideoToolbox already writes AVCC: 4-byte big-endian length before each NAL unit.
        var data = Data(count: CMBlockBufferGetDataLength(block))
        let copied = data.withUnsafeMutableBytes { buf in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: buf.count, destination: buf.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let micros = pts.isValid ? UInt64(max(0, pts.seconds * 1_000_000)) : Clock.nowMicros()
        send(.videoFrame(ptsMicros: micros, keyframe: keyframe, data: data))
    }

    private static func parameterSets(_ format: CMFormatDescription) -> [Data]? {
        var count = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                                 parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                                 nalUnitHeaderLengthOut: nil) == noErr else { return nil }
        var sets: [Data] = []
        for i in 0 ..< count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                                                                     parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                     nalUnitHeaderLengthOut: nil) == noErr, let pointer else { return nil }
            sets.append(Data(bytes: pointer, count: size))
        }
        return sets
    }
}
