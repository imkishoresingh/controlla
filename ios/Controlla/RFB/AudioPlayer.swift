import AVFoundation
import AudioToolbox

/// Decodes the Mac's sound: AAC-ELD, 48 kHz stereo, one 480-sample (10 ms) access unit per RTP
/// packet, with no header saying so — the configuration is fixed.
final class ELDDecoder {
    /// MPEG-4 AudioSpecificConfig: object type 39 (ER AAC-ELD), 48 kHz, 2 channels, 480-sample
    /// frames, no resilience tools, no SBR.
    static let audioSpecificConfig: [UInt8] = [0xF8, 0xE6, 0x50, 0x00]
    static let framesPerUnit: AVAudioFrameCount = 480

    let format: AVAudioFormat
    private let converter: AudioConverterRef
    private let input = UnsafeMutableRawPointer.allocate(byteCount: 8192, alignment: 16)
    private var inputSize = 0
    private var inputTaken = true
    private var description = AudioStreamPacketDescription()

    init?() {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)
        else { return nil }
        var source = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: Self.framesPerUnit, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        var converter: AudioConverterRef?
        guard AudioConverterNew(&source, format.streamDescription, &converter) == noErr, let converter else { return nil }
        // CoreAudio reads an AAC configuration from an MPEG-4 ES_Descriptor; the bare config is
        // the fallback.
        let cookies = [Self.esDescriptor(Self.audioSpecificConfig), Self.audioSpecificConfig]
        let accepted = cookies.contains { cookie in
            cookie.withUnsafeBytes {
                AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, UInt32($0.count), $0.baseAddress!) == noErr
            }
        }
        guard accepted else { AudioConverterDispose(converter); return nil }
        self.format = format
        self.converter = converter
    }

    deinit {
        AudioConverterDispose(converter)
        input.deallocate()
    }

    /// One access unit in, 480 frames of Float32 out.
    func decode(_ unit: Data) -> AVAudioPCMBuffer? {
        guard !unit.isEmpty, unit.count <= 8192,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.framesPerUnit) else { return nil }
        unit.withUnsafeBytes { input.copyMemory(from: $0.baseAddress!, byteCount: unit.count) }
        inputSize = unit.count
        inputTaken = false
        buffer.frameLength = Self.framesPerUnit // so the buffer list reports its room
        var frames = Self.framesPerUnit
        let status = AudioConverterFillComplexBuffer(converter, supplyUnit, Unmanaged.passUnretained(self).toOpaque(),
                                                     &frames, buffer.mutableAudioBufferList, nil)
        guard status == noErr || status == Self.drained, frames > 0 else { return nil }
        buffer.frameLength = frames
        return buffer
    }

    /// What the input callback returns once its one unit is used: "nothing more for now".
    fileprivate static let drained: OSStatus = 0x6E6F_6D72 // 'nomr'

    fileprivate func supply(_ packets: UnsafeMutablePointer<UInt32>, _ data: UnsafeMutablePointer<AudioBufferList>,
                            _ descriptions: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?) -> OSStatus {
        guard !inputTaken else { packets.pointee = 0; return Self.drained }
        inputTaken = true
        data.pointee.mNumberBuffers = 1
        data.pointee.mBuffers.mData = input
        data.pointee.mBuffers.mDataByteSize = UInt32(inputSize)
        data.pointee.mBuffers.mNumberChannels = 2
        description = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(inputSize))
        if let descriptions {
            withUnsafeMutablePointer(to: &description) { descriptions.pointee = $0 }
        }
        packets.pointee = 1
        return noErr
    }

    /// An AudioSpecificConfig inside an ES_Descriptor (ISO/IEC 14496-1): ES_ID 1, a
    /// DecoderConfigDescriptor for MPEG-4 audio, and the config as its DecoderSpecificInfo.
    static func esDescriptor(_ config: [UInt8]) -> [UInt8] {
        let specific: [UInt8] = [0x05, UInt8(config.count)] + config
        let decoderConfig: [UInt8] = [0x04, UInt8(13 + specific.count), 0x40, 0x15, 0x00, 0x18, 0x00,
                                      0, 0, 0, 0, 0, 0, 0, 0] + specific
        return [0x03, UInt8(3 + decoderConfig.count), 0x00, 0x01, 0x00] + decoderConfig
    }
}

private let supplyUnit: AudioConverterComplexInputDataProc = { _, packets, data, descriptions, context in
    Unmanaged<ELDDecoder>.fromOpaque(context!).takeUnretainedValue().supply(packets, data, descriptions)
}

/// Plays the Mac's sound as it arrives, behind a small cushion against Wi-Fi jitter: playback
/// starts once 60 ms is queued, the cushion grows by 40 ms (to at most 160 ms) after each
/// underrun and shrinks back by 40 ms after every 20 s without one, and anything that would queue
/// more than 60 ms beyond the cushion is dropped so the sound never drifts behind the picture.
/// The backlog limit always sits above the cushion, so a stalled player can always refill and
/// start again.
final class AudioPlayer {
    private let decoder: ELDDecoder
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "audio.play", qos: .userInteractive)
    private let lock = NSLock()
    private var queued: AVAudioFrameCount = 0
    private var playing = false
    private var cushion: AVAudioFrameCount = cushionMin
    private var cleanFrames = 0
    private var stopped = false

    private static let cushionMin: AVAudioFrameCount = 2880
    private static let cushionStep: AVAudioFrameCount = 1920
    private static let cushionMax: AVAudioFrameCount = 7680
    private static let headroom: AVAudioFrameCount = 2880
    private static let relaxAfter = 48000 * 20

    init?() {
        guard let decoder = ELDDecoder() else { return nil }
        self.decoder = decoder
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setPreferredIOBufferDuration(0.005)
        try? session.setActive(true)
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: decoder.format)
        do { try engine.start() } catch { return nil }
    }

    deinit { stop() }

    /// Takes one access unit (any thread).
    func enqueue(_ unit: Data) {
        queue.async { [weak self] in self?.play(unit) }
    }

    func stop() {
        lock.lock()
        let was = stopped
        stopped = true
        lock.unlock()
        guard !was else { return }
        node.stop()
        engine.stop()
    }

    private func play(_ unit: Data) {
        // Decoded even when dropped: each unit overlaps the next, so the decoder must see all.
        guard let buffer = decoder.decode(unit) else { return }
        if !engine.isRunning {
            // iOS stops the engine on a route change or an interruption; whatever was scheduled
            // is gone, so start over from an empty queue.
            node.stop()
            lock.lock()
            queued = 0
            playing = false
            lock.unlock()
            guard (try? engine.start()) != nil else { return }
        }
        lock.lock()
        if stopped { lock.unlock(); return }
        if playing, queued == 0 {
            // Ran dry: hold off until a bigger cushion has built up again.
            playing = false
            cushion = min(cushion + Self.cushionStep, Self.cushionMax)
            cleanFrames = 0
            lock.unlock()
            node.pause()
            lock.lock()
        } else if playing {
            cleanFrames += Int(buffer.frameLength)
            if cleanFrames >= Self.relaxAfter {
                // A long stretch without running dry: give back some of the added delay.
                cleanFrames = 0
                cushion = max(cushion - Self.cushionStep, Self.cushionMin)
            }
        }
        if queued + buffer.frameLength > cushion + Self.headroom {
            lock.unlock()
            return
        }
        queued += buffer.frameLength
        let startNow = !playing && queued >= cushion
        if startNow { playing = true }
        lock.unlock()

        let frames = buffer.frameLength
        node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.queued -= min(self.queued, frames)
            self.lock.unlock()
        }
        if startNow { node.play() }
    }
}
