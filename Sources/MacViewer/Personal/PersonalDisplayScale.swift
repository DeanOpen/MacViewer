import Foundation

/// "Actual size" shows one remote pixel per point, so a 1080p remote keeps its
/// physical size on Retina. "Native pixels" keeps upstream's one remote pixel
/// per backing pixel.
enum PersonalDisplayScale {
    static let pointSizedKey = "MacViewer.personal.pointSized"

    static func isPointSized(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: pointSizedKey) as? Bool ?? true
    }

    static func viewportSize(imageSize: CGSize, backingScale: CGFloat, pointSized: Bool) -> CGSize {
        let divisor = pointSized ? 1 : max(1, backingScale)
        return CGSize(width: imageSize.width / divisor, height: imageSize.height / divisor)
    }
}

enum PersonalViewMode: CaseIterable {
    case fit, actualSize, nativePixels

    var title: String {
        switch self {
        case .fit: "Fit to window"
        case .actualSize: "Actual size"
        case .nativePixels: "Native pixels"
        }
    }

    static func current(scale: RemoteDisplayScale, pointSized: Bool) -> Self {
        scale == .fit ? .fit : (pointSized ? .actualSize : .nativePixels)
    }

    func apply(defaults: UserDefaults = .standard) {
        defaults.set((self == .fit ? RemoteDisplayScale.fit : .actualSize).rawValue, forKey: RemoteDisplayScale.storageKey)
        if self != .fit { defaults.set(self == .actualSize, forKey: PersonalDisplayScale.pointSizedKey) }
    }
}
