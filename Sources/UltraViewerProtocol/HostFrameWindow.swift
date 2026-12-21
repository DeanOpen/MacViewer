import Foundation

/// Frames sent to the viewer and not acknowledged yet (ASCII 18), like the
/// Windows host's `FrameSentNhungChuaAck` counter. Waiting for each
/// acknowledgment before the next frame limited a relayed session to two or
/// three frames a second, whatever the bandwidth.
struct HostFrameWindow: Sendable, Equatable {
    static let maximumFrames = 4
    /// Large frames still go one at a time, so a slow uplink never queues
    /// several stale screens.
    static let maximumBytes = 256 * 1024

    private var sizes: [Int] = []

    var isEmpty: Bool { sizes.isEmpty }
    var bytes: Int { sizes.reduce(0, +) }
    var hasRoom: Bool { isEmpty || (sizes.count < Self.maximumFrames && bytes < Self.maximumBytes) }

    mutating func sent(bytes: Int) { sizes.append(max(0, bytes)) }

    /// False for an acknowledgment that matches no frame.
    mutating func acknowledged() -> Bool {
        guard !sizes.isEmpty else { return false }
        sizes.removeFirst()
        return true
    }

    mutating func reset() { sizes.removeAll() }
}
