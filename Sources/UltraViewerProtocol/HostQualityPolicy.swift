import Foundation

/// The viewer's quality preset (`31|||N`). The host records it for diagnostics;
/// it never changes the canvas, colour mode, pacing or wire commands.
public enum HostQualityPolicy {
    /// Parses the ASCII viewer command `31|||N`; nil for any other payload.
    public static func parse(_ payload: Data) -> Int? {
        let prefix = Data("31|||".utf8)
        guard payload.starts(with: prefix) else { return nil }
        let digits = payload.dropFirst(prefix.count)
        guard !digits.isEmpty, digits.count <= 4,
              digits.allSatisfy({ (48...57).contains($0) }),
              let value = Int(String(decoding: digits, as: UTF8.self)) else { return nil }
        return min(100, max(0, value))
    }
}
