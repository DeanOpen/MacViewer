import Foundation
import UltraViewerProtocol

/// Some Windows hosts send no monitor list. A desktop about two or three 16:9
/// screens wide is then split into equal columns, labeled as an estimate.
/// Crop and input use the same columns, so clicks always land where the image shows.
enum PersonalEstimatedMonitors {
    static func estimate(width: Int, height: Int) -> [RemoteMonitor] {
        guard width > 0, height > 0 else { return [] }
        let columns = min(4, Int((Double(width) / (Double(height) * 16 / 9)).rounded()))
        guard columns >= 2 else { return [] }
        let step = width / columns
        let wire = (0..<columns).map { column in
            let left = column * step
            let right = column == columns - 1 ? width : left + step
            return "\(left):0:\(right):\(height)|"
        }.joined()
        return (try? RemoteControlCommands.monitors(from: Data(wire.utf8))) ?? []
    }

    /// The info to use for this frame, or nil when nothing changes. A real
    /// monitor list from the host always wins over an estimate.
    static func update(_ info: RemoteSessionInfo, imageWidth: Int, imageHeight: Int,
                       wasEstimated: Bool) -> (info: RemoteSessionInfo, isEstimated: Bool)? {
        guard info.monitors.isEmpty || wasEstimated else { return nil }
        let monitors = estimate(width: imageWidth, height: imageHeight)
        guard monitors != info.monitors else { return nil }
        var updated = info
        updated.monitors = monitors
        updated.virtualLeft = 0
        updated.virtualTop = 0
        return (updated, !monitors.isEmpty)
    }
}
