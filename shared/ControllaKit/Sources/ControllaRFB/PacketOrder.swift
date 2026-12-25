import Foundation

/// Puts packets that overtook each other on the way back into sending order.
///
/// Wi-Fi often delivers a packet a few places late, above all in the burst of a keyframe. Taken as
/// it comes, that looks like a loss, and a loss costs the picture until the Mac's next keyframe. So
/// the packets behind a missing one are kept back for a moment, in which it usually turns up; only
/// after that does it count as lost. Packets that arrive in order are never delayed, except the
/// first few of a stream, which wait so that it starts with the right one.
///
/// Times are in seconds, on any clock that never goes backwards.
public struct PacketOrder<Packet> {
    private struct Held {
        let seq: UInt16, packet: Packet, arrived: TimeInterval
    }

    private let hold: TimeInterval, startHold: TimeInterval, capacity: Int
    /// The packet due next; nil until the stream has started.
    private var next: UInt16?
    /// Packets not handed on yet: `held[head...]`, in sending order.
    private var held: [Held] = []
    private var head = 0

    public init(hold: TimeInterval = 0.015, startHold: TimeInterval = 0.008, capacity: Int = 4096) {
        self.hold = hold
        self.startHold = startHold
        self.capacity = capacity
    }

    /// Forgets everything, for a new stream.
    public mutating func reset() {
        next = nil
        held.removeAll(keepingCapacity: true)
        head = 0
    }

    /// Adds a packet as it arrived. One that comes again, or after it was given up on, is dropped.
    public mutating func add(_ packet: Packet, seq: UInt16, at now: TimeInterval) {
        if let next, Self.distance(from: next, to: seq) < 0 { return }
        // It is nearly always the newest, so its place is looked for from the back.
        var place = held.count
        while place > head {
            let ahead = Self.distance(from: held[place - 1].seq, to: seq)
            if ahead == 0 { return }
            if ahead > 0 { break }
            place -= 1
        }
        held.insert(Held(seq: seq, packet: packet, arrived: now), at: place)
    }

    /// The next packet in sending order and how many were lost just before it, or nil when there is
    /// none, or one before it may still come.
    public mutating func take(at now: TimeInterval) -> (packet: Packet, lost: Int)? {
        guard head < held.count else { return nil }
        let first = held[head]
        if first.seq != next, held.count - head <= capacity, let deadline, now < deadline { return nil }
        head += 1
        if head == held.count {
            held.removeAll(keepingCapacity: true)
            head = 0
        }
        let lost = next.map { Self.distance(from: $0, to: first.seq) } ?? 0
        next = first.seq &+ 1
        return (first.packet, lost)
    }

    /// When `take` will hand on what is being kept back even if no other packet arrives; nil when
    /// nothing is.
    public var deadline: TimeInterval? {
        guard head < held.count, held[head].seq != next else { return nil }
        let oldest = held[head...].lazy.map(\.arrived).min()!
        return oldest + (next == nil ? startHold : hold)
    }

    /// Sequence numbers wrap around, so "ahead" is whichever way is shorter.
    private static func distance(from a: UInt16, to b: UInt16) -> Int { Int(Int16(bitPattern: b &- a)) }
}
