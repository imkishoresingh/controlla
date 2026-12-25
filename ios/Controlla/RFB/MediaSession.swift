import ControllaRFB
import CoreMedia
import Foundation
import Network
import VideoToolbox

/// Screen Sharing's High Performance media stream: the Mac's hardware-encoded HEVC or H.264 and its
/// AAC-ELD sound over SRTP/UDP,
/// sent from its ports to the same port numbers here. This receives it, puts pictures back
/// together, decodes them in hardware and keeps the Mac fed with the RTCP it expects (receiver
/// reports, rate reports, keyframe requests).
final class MediaSession {
    /// Called on the media thread with each decoded picture.
    var onPicture: ((CVPixelBuffer) -> Void)?
    /// Called on the media thread when the stream can't continue.
    var onFailure: ((String) -> Void)?
    /// Called once, on the media thread, when this iPhone can't decode the Mac's HEVC in hardware:
    /// the stream should be offered again as H.264 only.
    var onHEVCUnavailable: (() -> Void)?
    /// Called on the audio thread with each of the Mac's sound units (AAC-ELD, 10 ms each).
    var onSound: ((Data) -> Void)?

    private enum Codec { case h264, hevc }
    private static let h264Payload: UInt8 = 123, hevcPayload: UInt8 = 100

    private let offer: MediaOffer
    private let audioLeg: UDPLeg
    private let videoLeg: UDPLeg
    private let audioOut: SRTPContext
    private let videoOut: SRTPContext
    private let videoIn: SRTPContext
    private let audioIn: SRTPContext
    private var codec = Codec.h264
    private var hevcGivenUp = false
    private var failedKeyframes = 0
    private var nextSoundSeq: UInt16?

    private let lock = NSLock()
    private var stopped = false
    private var timer: DispatchSourceTimer?
    private var tick = 0

    // Video receive state (media thread, plus what the timer reads under `lock`).
    private var mediaSSRC: UInt32?
    private var firstSeq: UInt32?
    private var highestSeq: UInt32 = 0
    private var received: UInt32 = 0
    private var lossBurst = 0
    private var newestTimestamp: UInt32?
    private var waitingForKeyframe = true
    private var lastKeyframeRequest = Date.distantPast
    private var lastPacket = Date()
    private let started = Date()

    // Picture assembly (media thread).
    private var order = PacketOrder<RTP>()
    private var pictureTimestamp: UInt32?
    private var units: [Data] = []
    private var fragment: Data?
    private var pictureBroken = false
    private var parameterSets: [Data] = []

    // Decoding.
    private var decoder: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var decoderSets: [Data] = []

    init?(host: NWEndpoint.Host, audioPort: UInt16, videoPort: UInt16, offer: MediaOffer) {
        guard let audioOut = SRTPContext(master: offer.audio.toMac),
              let videoOut = SRTPContext(master: offer.video.toMac),
              let videoIn = SRTPContext(master: offer.video.fromMac),
              let audioIn = SRTPContext(master: offer.audio.fromMac),
              let audioLeg = UDPLeg(host: host, port: audioPort, receiveBuffer: 1 << 20),
              let videoLeg = UDPLeg(host: host, port: videoPort, receiveBuffer: 8 << 20)
        else { return nil }
        self.offer = offer
        self.audioOut = audioOut
        self.videoOut = videoOut
        self.videoIn = videoIn
        self.audioIn = audioIn
        self.audioLeg = audioLeg
        self.videoLeg = videoLeg
    }

    deinit { stop() }

    func start() {
        audioLeg.start { [weak self] datagram in self?.receiveSound(datagram) }
        // Packets kept back behind a missing one are let go in time even if nothing else arrives.
        videoLeg.start(due: { [weak self] in self?.order.deadline },
                       overdue: { [weak self] in self?.assembleInOrder() }) { [weak self] datagram in
            self?.receiveVideo(datagram)
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "media.reports", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.periodic() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        lock.lock()
        let was = stopped
        stopped = true
        lock.unlock()
        guard !was else { return }
        timer?.cancel()
        audioLeg.close()
        videoLeg.close()
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
    }

    /// Asks for a keyframe (the stream has no other way to recover from a loss here).
    func requestKeyframe() {
        lock.lock()
        waitingForKeyframe = true
        lastKeyframeRequest = .distantPast
        lock.unlock()
    }

    // MARK: Receiving

    private struct RTP {
        let marker: Bool, payloadType: UInt8, seq: UInt16, timestamp: UInt32, ssrc: UInt32
        let bytes: [UInt8], payload: Range<Int>
    }

    private static func rtp(_ packet: Data) -> RTP? {
        let p = [UInt8](packet)
        guard p.count >= 12 else { return nil }
        var offset = 12 + 4 * Int(p[0] & 0x0F)
        if p[0] & 0x10 != 0 {
            guard p.count >= offset + 4 else { return nil }
            offset += 4 + 4 * (Int(p[offset + 2]) << 8 | Int(p[offset + 3]))
        }
        var end = p.count
        if p[0] & 0x20 != 0, let pad = p.last { end -= Int(pad) }
        guard offset < end else { return nil }
        return RTP(marker: p[1] & 0x80 != 0, payloadType: p[1] & 0x7F,
                   seq: UInt16(p[2]) << 8 | UInt16(p[3]),
                   timestamp: UInt32(p[4]) << 24 | UInt32(p[5]) << 16 | UInt32(p[6]) << 8 | UInt32(p[7]),
                   ssrc: UInt32(p[8]) << 24 | UInt32(p[9]) << 16 | UInt32(p[10]) << 8 | UInt32(p[11]),
                   bytes: p, payload: offset ..< end)
    }

    private func receiveSound(_ datagram: Data) {
        guard datagram.count >= 12, !(192 ... 223).contains(datagram[datagram.startIndex + 1]),
              let onSound, let packet = audioIn.unprotectRTP(datagram), let rtp = Self.rtp(packet),
              rtp.payloadType == 101 else { return }
        if let expected = nextSoundSeq, Int16(bitPattern: rtp.seq &- expected) < 0 { return } // late
        nextSoundSeq = rtp.seq &+ 1
        onSound(Data(rtp.bytes[rtp.payload]))
    }

    private func receiveVideo(_ datagram: Data) {
        guard datagram.count >= 12 else { return }
        let second = datagram[datagram.startIndex + 1]
        if (192 ... 223).contains(second) {   // the Mac's own RTCP: proof of life
            lock.lock(); lastPacket = Date(); lock.unlock()
            return
        }
        guard let packet = videoIn.unprotectRTP(datagram), let rtp = Self.rtp(packet),
              rtp.payloadType == Self.h264Payload || rtp.payloadType == Self.hevcPayload else { return }
        if rtp.payloadType == Self.hevcPayload, hevcGivenUp { return }

        lock.lock()
        lastPacket = Date()
        if rtp.ssrc != mediaSSRC {
            mediaSSRC = rtp.ssrc
            firstSeq = UInt32(rtp.seq)
            highestSeq = UInt32(rtp.seq)
            received = 0
            waitingForKeyframe = true
            order.reset()
        }
        received &+= 1
        let ahead = Int(Int16(bitPattern: rtp.seq &- UInt16(truncatingIfNeeded: highestSeq)))
        if ahead > 0 { highestSeq &+= UInt32(ahead) }
        if let newest = newestTimestamp {
            let diff = rtp.timestamp &- newest
            if diff != 0, diff < 0x7FFF_FFFF { newestTimestamp = rtp.timestamp }
        } else {
            newestTimestamp = rtp.timestamp
        }
        lock.unlock()

        order.add(rtp, seq: rtp.seq, at: UDPLeg.now)
        assembleInOrder()
    }

    /// Puts pictures together from the packets whose turn has come.
    private func assembleInOrder() {
        while let (rtp, lost) = order.take(at: UDPLeg.now) { assemble(rtp, afterLosing: lost) }
    }

    private func assemble(_ rtp: RTP, afterLosing lost: Int) {
        let packetCodec: Codec = rtp.payloadType == Self.hevcPayload ? .hevc : .h264
        if packetCodec != codec {
            codec = packetCodec
            parameterSets = []
            if let decoder { VTDecompressionSessionInvalidate(decoder) }
            decoder = nil
            pictureTimestamp = nil
            requestKeyframe()
        }
        if lost > 0 {
            lock.lock()
            lossBurst = max(lossBurst, min(lost, 15))
            waitingForKeyframe = true
            lock.unlock()
        }

        if rtp.timestamp != pictureTimestamp {
            pictureTimestamp = rtp.timestamp
            units = []
            fragment = nil
            pictureBroken = lost > 0
        } else if lost > 0 {
            pictureBroken = true
        }
        if !pictureBroken, !take(Array(rtp.bytes[rtp.payload])) {
            pictureBroken = true
        }
        guard rtp.marker else { return }
        defer { pictureTimestamp = nil; units = []; fragment = nil }
        guard !pictureBroken, fragment == nil, !units.isEmpty else { return }
        finishPicture()
    }

    private func take(_ payload: [UInt8]) -> Bool {
        codec == .hevc ? takeHEVC(payload) : takeH264(payload)
    }

    /// Adds one RTP payload of HEVC (RFC 7798, one picture per packet run, no decoding order numbers).
    private func takeHEVC(_ payload: [UInt8]) -> Bool {
        guard payload.count > 2 else { return false }
        switch (payload[0] >> 1) & 0x3F {
        case 48: // aggregation packet
            var o = 2
            while o + 2 <= payload.count {
                let size = Int(payload[o]) << 8 | Int(payload[o + 1])
                o += 2
                guard size >= 2, o + size <= payload.count else { return false }
                units.append(Data(payload[o ..< o + size]))
                o += size
            }
        case 49: // fragmentation unit
            guard payload.count > 3 else { return false }
            let header = payload[2]
            if header & 0x80 != 0 {
                guard fragment == nil else { return false }
                fragment = Data([payload[0] & 0x81 | (header & 0x3F) << 1, payload[1]])
            }
            guard fragment != nil else { return false }
            fragment!.append(contentsOf: payload[3...])
            if header & 0x40 != 0 { units.append(fragment!); fragment = nil }
        case 0 ... 47:
            guard fragment == nil else { return false }
            units.append(Data(payload))
        default:
            return false
        }
        return true
    }

    /// Adds one RTP payload of H.264 (RFC 6184, plus Apple's sample-description unit).
    private func takeH264(_ payload: [UInt8]) -> Bool {
        guard let first = payload.first else { return false }
        switch first & 0x1F {
        case 18: // Apple: an MP4 sample description whose avcC holds the parameter sets
            guard let sets = Self.parameterSets(fromSampleDescription: payload) else { return false }
            units.append(contentsOf: sets)
        case 24: // STAP-A
            var o = 1
            while o + 2 <= payload.count {
                let size = Int(payload[o]) << 8 | Int(payload[o + 1])
                o += 2
                guard size > 0, o + size <= payload.count else { return false }
                units.append(Data(payload[o ..< o + size]))
                o += size
            }
        case 28: // FU-A
            guard payload.count >= 2 else { return false }
            let header = payload[1]
            if header & 0x80 != 0 {
                guard fragment == nil else { return false }
                fragment = Data([first & 0xE0 | header & 0x1F])
            }
            guard fragment != nil else { return false }
            fragment!.append(contentsOf: payload[2...])
            if header & 0x40 != 0 { units.append(fragment!); fragment = nil }
        case 1 ... 23:
            guard fragment == nil else { return false }
            units.append(Data(payload))
        default:
            return false
        }
        return true
    }

    private func nalType(_ unit: Data) -> UInt8 {
        codec == .hevc ? (unit[unit.startIndex] >> 1) & 0x3F : unit[unit.startIndex] & 0x1F
    }

    private func finishPicture() {
        let types = units.map(nalType)
        let setTypes: [UInt8] = codec == .hevc ? [32, 33, 34] : [7, 8]
        let skipTypes: [UInt8] = setTypes + (codec == .hevc ? [35] : [9]) // parameter sets, delimiters
        let inBand = units.filter { setTypes.contains(nalType($0)) }
        if !inBand.isEmpty { parameterSets = inBand }
        let slices = units.filter { !skipTypes.contains(nalType($0)) }
        guard !slices.isEmpty else { return }
        let isKeyframe = codec == .hevc ? types.contains { (16 ... 23).contains($0) } : types.contains(5)

        lock.lock()
        let waiting = waitingForKeyframe
        if isKeyframe { waitingForKeyframe = false }
        lock.unlock()
        if waiting && !isKeyframe { return }

        if isKeyframe, parameterSets != decoderSets || decoder == nil {
            configureDecoder()
        }
        guard let decoder, let format else { return }
        guard let sample = Self.sampleBuffer(slices, format: format) else { return }
        let status = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            guard let self else { return }
            if status == noErr, let image {
                if isKeyframe { self.failedKeyframes = 0 }
                self.onPicture?(image)
            } else {
                if isKeyframe { self.keyframeFailed() }
                self.requestKeyframe()
            }
        }
        if status != noErr {
            VTDecompressionSessionInvalidate(decoder)
            self.decoder = nil
            if isKeyframe { keyframeFailed() }
            requestKeyframe()
        }
    }

    /// HEVC keyframes that keep failing mean this iPhone can't decode the Mac's format.
    private func keyframeFailed() {
        failedKeyframes += 1
        if codec == .hevc, failedKeyframes >= 3 { giveUpOnHEVC() }
    }

    private func giveUpOnHEVC() {
        guard !hevcGivenUp else { return }
        hevcGivenUp = true
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
        onHEVCUnavailable?()
    }

    private func configureDecoder() {
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
        let order: [UInt8] = codec == .hevc ? [32, 33, 34] : [7, 8]
        let sets = order.compactMap { type in parameterSets.first { nalType($0) == type } }
        guard sets.count == order.count else { return }
        let bytes = sets.map { [UInt8]($0) }
        let pointers = bytes.map { b -> UnsafePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: b.count)
            p.initialize(from: b, count: b.count)
            return UnsafePointer(p)
        }
        defer { pointers.forEach { UnsafeMutablePointer(mutating: $0).deallocate() } }
        let sizes = bytes.map(\.count)
        var description: CMFormatDescription?
        let status: OSStatus
        if codec == .hevc {
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
        } else {
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        }
        guard status == noErr, let description else {
            if codec == .hevc { giveUpOnHEVC() }
            return
        }
        // HEVC (which can carry HDR) is left in the decoder's own format, so its 10-bit PQ survives
        // to the display; H.264 is always 8-bit SDR and goes out as BGRA.
        var attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        if codec == .h264 { attributes[kCVPixelBufferPixelFormatTypeKey] = kCVPixelFormatType_32BGRA }
        let specification: [CFString: Any] = codec == .hevc
            ? [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] : [:]
        var session: VTDecompressionSession?
        let created = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: description,
                                                   decoderSpecification: specification as CFDictionary,
                                                   imageBufferAttributes: attributes as CFDictionary,
                                                   outputCallback: nil, decompressionSessionOut: &session)
        guard created == noErr, let session else {
            if codec == .hevc { giveUpOnHEVC() }
            return
        }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        decoder = session
        format = description
        decoderSets = parameterSets
    }

    private static func sampleBuffer(_ nals: [Data], format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var avcc = Data()
        for n in nals {
            let len = UInt32(n.count).bigEndian
            withUnsafeBytes(of: len) { avcc.append(contentsOf: $0) }
            avcc.append(n)
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr
        else { return nil }
        return sample
    }

    private static func parameterSets(fromSampleDescription b: [UInt8]) -> [Data]? {
        let tag: [UInt8] = Array("avcC".utf8)
        guard b.count > 16, let at = (4 ... b.count - 4).first(where: { Array(b[$0 ..< $0 + 4]) == tag }) else { return nil }
        let boxSize = Int(b[at - 4]) << 24 | Int(b[at - 3]) << 16 | Int(b[at - 2]) << 8 | Int(b[at - 1])
        let end = min(b.count, at - 4 + boxSize)
        var o = at + 4 + 5
        var sets: [Data] = []
        func read(_ count: Int) -> Bool {
            for _ in 0 ..< count {
                guard o + 2 <= end else { return false }
                let len = Int(b[o]) << 8 | Int(b[o + 1])
                o += 2
                guard len > 0, o + len <= end else { return false }
                sets.append(Data(b[o ..< o + len]))
                o += len
            }
            return true
        }
        guard o < end else { return nil }
        let spsCount = Int(b[o] & 0x1F); o += 1
        guard read(spsCount), o < end else { return nil }
        let ppsCount = Int(b[o]); o += 1
        guard read(ppsCount) else { return nil }
        return sets
    }

    // MARK: Reports (every 50 ms)

    private func periodic() {
        tick += 1
        lock.lock()
        if stopped { lock.unlock(); return }
        let media = mediaSSRC
        let expected = firstSeq.map { highestSeq &- $0 &+ 1 } ?? 0
        let lost = expected > received ? expected - received : 0
        let highest = highestSeq
        let newest = newestTimestamp
        let burst = lossBurst
        lossBurst = 0
        var owesRequest = false
        if waitingForKeyframe, Date().timeIntervalSince(lastKeyframeRequest) >= 0.5 {
            owesRequest = true
            lastKeyframeRequest = Date()
        }
        let silent = Date().timeIntervalSince(lastPacket)
        let count = received
        lock.unlock()

        let ssrc = offer.video.ssrc
        if tick % 20 == 1 {
            // Receiver reports on both legs, once a second.
            var rr = Writer()
            if let media {
                rr.u8(0x81); rr.u8(201); rr.u16(7); rr.u32(ssrc)
                rr.u32(media)
                rr.u32(min(lost, 0xFF_FFFF))
                rr.u32(highest); rr.u32(0); rr.u32(0); rr.u32(0)
            } else {
                rr.u8(0x80); rr.u8(201); rr.u16(1); rr.u32(ssrc)
            }
            videoLeg.send(videoOut.protectRTCP(rr.data))

            var arr = Writer()
            arr.u8(0x80); arr.u8(201); arr.u16(1); arr.u32(offer.audio.ssrc)
            arr.u8(0x81); arr.u8(202); arr.u16(2); arr.u32(offer.audio.ssrc); arr.u32(0x0100_0000)
            audioLeg.send(audioOut.protectRTCP(arr.data))
        }
        if let newest {
            // Rate report ("RCTL"): tells the Mac's encoder the path is clear up to 60 Mbit/s.
            var r = Writer()
            r.u8(0x80); r.u8(204); r.u16(7); r.u32(ssrc)
            r.data.append(contentsOf: Array("RCTL".utf8))
            r.u8(0x85); r.u8(0); r.u16(4)
            r.u16(UInt16(truncatingIfNeeded: newest >> 8))
            r.u32(0)
            r.u16(0)
            r.u16(UInt16(truncatingIfNeeded: Int(Date().timeIntervalSince(started) * 1024)))
            r.u16(0)
            r.u16(UInt16(burst) << 12 | UInt16(count & 0xFFF))
            r.u16(60000)
            videoLeg.send(videoOut.protectRTCP(r.data))
        }
        if owesRequest {
            // Picture Loss Indication: the Mac answers with a keyframe (at most one a second).
            var pli = Writer()
            pli.u8(0x81); pli.u8(206); pli.u16(2); pli.u32(ssrc); pli.u32(media ?? 0)
            videoLeg.send(videoOut.protectRTCP(pli.data))
        }
        if silent > 15 {
            onFailure?("The Mac's video stream stopped.")
            stop()
        }
    }
}

/// A UDP socket bound to `port` here and connected to the same port on the Mac.
final class UDPLeg {
    private let fd: Int32
    private var thread: Thread?
    private var closed = false

    init?(host: NWEndpoint.Host, port: UInt16, receiveBuffer: Int32) {
        var storage = sockaddr_storage()
        var length: socklen_t = 0
        var family: Int32 = AF_INET
        switch host {
        case let .ipv4(address):
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            address.rawValue.withUnsafeBytes { memcpy(&sin.sin_addr, $0.baseAddress!, 4) }
            withUnsafeBytes(of: sin) { memcpy(&storage, $0.baseAddress!, $0.count) }
            length = socklen_t(MemoryLayout<sockaddr_in>.size)
        case let .ipv6(address):
            family = AF_INET6
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            address.rawValue.withUnsafeBytes { memcpy(&sin6.sin6_addr, $0.baseAddress!, 16) }
            sin6.sin6_scope_id = UInt32(address.interface?.index ?? 0)
            withUnsafeBytes(of: sin6) { memcpy(&storage, $0.baseAddress!, $0.count) }
            length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        default:
            return nil
        }
        fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var buffer = receiveBuffer
        while buffer >= 1 << 18, setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size)) != 0 {
            buffer /= 2
        }
        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var local = sockaddr_storage()
        if family == AF_INET {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            withUnsafeBytes(of: sin) { memcpy(&local, $0.baseAddress!, $0.count) }
        } else {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            withUnsafeBytes(of: sin6) { memcpy(&local, $0.baseAddress!, $0.count) }
        }
        let ok = withUnsafePointer(to: &local) { l in
            l.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 }
        } && withUnsafePointer(to: &storage) { r in
            r.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) == 0 }
        }
        guard ok else { Darwin.close(fd); return nil }
    }

    /// The clock `due` times are on, in seconds.
    static var now: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// Calls `handler` with each datagram, on a thread of the leg's own. If `due` names a time and
    /// nothing arrives before it, `overdue` is called then, on the same thread.
    func start(due: @escaping () -> TimeInterval? = { nil }, overdue: @escaping () -> Void = {},
               _ handler: @escaping (Data) -> Void) {
        let fd = self.fd
        let thread = Thread { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 65536)
            while let self, !self.closed {
                if let due = due() {
                    var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let milliseconds = max((due - Self.now) * 1000, 0).rounded(.up)
                    if poll(&wait, 1, Int32(milliseconds)) == 0 { overdue(); continue }
                }
                let n = recv(fd, &buffer, buffer.count, 0)
                if n > 0 { handler(Data(buffer[0 ..< n])) }
                else if n < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR, errno != ECONNREFUSED { break }
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
        self.thread = thread
    }

    func send(_ data: Data) {
        guard !closed else { return }
        _ = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, data.count, 0) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        // Closed at once, so a new stream can bind the same port straight away.
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}
