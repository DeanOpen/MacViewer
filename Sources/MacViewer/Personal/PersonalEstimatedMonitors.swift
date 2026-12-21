import CoreGraphics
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

    /// Columns without the pure-black rows Windows paints where no monitor
    /// covers the virtual desktop (monitors of different heights). Dark
    /// wallpapers are never pure black across a whole row, so they stay.
    static func estimate(image: CGImage) -> [RemoteMonitor] {
        let width = image.width, height = image.height
        let columns = estimate(width: width, height: height)
        if columns.isEmpty { return stacked(width: width, height: height, pixels: { rgba(image) }) }
        guard let pixels = rgba(image) else { return columns }
        func isBlack(row y: Int, from left: Int, to right: Int) -> Bool {
            var x = left
            while x < right {
                let i = (y * width + x) * 4
                if pixels[i] != 0 || pixels[i + 1] != 0 || pixels[i + 2] != 0 { return false }
                x += 4
            }
            return true
        }
        let wire = columns.map { column -> String in
            let left = Int(column.left), right = Int(column.right)
            var top = 0, bottom = height
            while top < height, isBlack(row: top, from: left, to: right) { top += 1 }
            while bottom > top, isBlack(row: bottom - 1, from: left, to: right) { bottom -= 1 }
            // A frame that is mostly black (still loading, screen off) is not evidence.
            if bottom - top < height / 2 { (top, bottom) = (0, height) }
            return "\(left):\(top):\(right):\(bottom)|"
        }.joined()
        return (try? RemoteControlCommands.monitors(from: Data(wire.utf8))) ?? columns
    }

    /// Two monitors one above the other share the full width, so no black area
    /// marks the boundary. Try the usual monitor heights for this width whose
    /// sum is the desktop height, and keep the split at the sharpest row change
    /// (one monitor's taskbar meeting the other's content).
    /// `pixels` is read only when there are several splits to choose from: a
    /// single-screen host without a monitor list asks again on every frame.
    static func stacked(width: Int, height: Int, pixels: () -> [UInt8]?) -> [RemoteMonitor] {
        guard width > 0, height > width / 2 else { return [] }
        let ratios: [Double] = [16.0 / 9, 16.0 / 10, 4.0 / 3, 5.0 / 4, 3.0 / 2, 21.0 / 9]
        let heights = ratios.map { Int((Double(width) / $0).rounded()) }
        let fits = { (h: Int) in heights.contains { abs($0 - h) <= 2 } }
        var splits = heights.filter { $0 < height && fits(height - $0) }
        if splits.isEmpty {
            let ratio = Double(width) / (Double(height) / 2)
            guard (1.2...2.5).contains(ratio) else { return [] }
            splits = [height / 2]
        }
        let pixels = splits.count > 1 ? pixels() : nil
        func edge(_ y: Int) -> Int {
            guard let pixels, y > 0, y < height else { return 0 }
            var total = 0, x = 0
            while x < width {
                let a = ((y - 1) * width + x) * 4, b = (y * width + x) * 4
                total += abs(Int(pixels[a]) - Int(pixels[b])) + abs(Int(pixels[a + 1]) - Int(pixels[b + 1]))
                    + abs(Int(pixels[a + 2]) - Int(pixels[b + 2]))
                x += 4
            }
            return total
        }
        let split = splits.max { edge($0) < edge($1) } ?? splits[0]
        let wire = "0:0:\(width):\(split)|0:\(split):\(width):\(height)|"
        return (try? RemoteControlCommands.monitors(from: Data(wire.utf8))) ?? []
    }

    private static func rgba(_ image: CGImage) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return drawn ? pixels : nil
    }

    /// The info to use for this frame, or nil when nothing changes. A real
    /// monitor list from the host always wins over an estimate. This runs on the
    /// main actor for every frame, so the image is scanned only when its size
    /// allows more than one monitor.
    static func update(_ info: RemoteSessionInfo, image: CGImage,
                       wasEstimated: Bool) -> (info: RemoteSessionInfo, isEstimated: Bool)? {
        guard info.monitors.isEmpty || wasEstimated else { return nil }
        if wasEstimated {
            let stackedRows = info.monitors.count > 1 && info.monitors.allSatisfy { $0.left == 0 && Int($0.right) == image.width }
            let covered = stackedRows ? info.monitors.map({ Int($0.bottom) }).max() == image.height
                : info.monitors.map({ Int($0.right) }).max() == image.width
            if covered { return nil }
        }
        let monitors = estimate(image: image)
        guard monitors != info.monitors else { return nil }
        var updated = info
        updated.monitors = monitors
        updated.virtualLeft = 0
        updated.virtualTop = 0
        return (updated, !monitors.isEmpty)
    }
}
