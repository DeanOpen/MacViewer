import AppKit
import Foundation
import Testing
@testable import UltraViewerProtocol
@testable import MacViewer

private func freshDefaults(_ name: String = #function) -> UserDefaults {
    let defaults = UserDefaults(suiteName: "PersonalUXTests.\(name)")!
    defaults.removePersistentDomain(forName: "PersonalUXTests.\(name)")
    return defaults
}

struct PersonalMetricsTests {
    @Test func interfaceSizeScales() {
        #expect(PersonalInterfaceSize.allCases.map(\.scale) == [0.9, 1.0, 1.2, 1.4])
        #expect(PersonalMetrics(scale: 1.2).size(10) == 12)
    }

    @Test func interfaceSizeDefaultsToMedium() {
        let defaults = freshDefaults()
        #expect(PersonalInterfaceSize.current(defaults) == .medium)
        defaults.set("huge", forKey: PersonalInterfaceSize.storageKey)
        #expect(PersonalInterfaceSize.current(defaults) == .medium)
        defaults.set(PersonalInterfaceSize.large.rawValue, forKey: PersonalInterfaceSize.storageKey)
        #expect(PersonalInterfaceSize.current(defaults) == .large)
    }
}

struct PersonalDisplayScaleTests {
    @Test func pointSizedShowsOneRemotePixelPerPoint() {
        let size = CGSize(width: 1920, height: 1080)
        #expect(PersonalDisplayScale.viewportSize(imageSize: size, backingScale: 2, pointSized: true) == size)
        #expect(PersonalDisplayScale.viewportSize(imageSize: size, backingScale: 2, pointSized: false)
                == CGSize(width: 960, height: 540))
        #expect(PersonalDisplayScale.viewportSize(imageSize: size, backingScale: 0, pointSized: false) == size)
    }

    @Test func savedActualSizeReadsAsPointSized() {
        let defaults = freshDefaults()
        #expect(PersonalDisplayScale.isPointSized(defaults))
        PersonalViewMode.nativePixels.apply(defaults: defaults)
        #expect(defaults.string(forKey: RemoteDisplayScale.storageKey) == RemoteDisplayScale.actualSize.rawValue)
        #expect(!PersonalDisplayScale.isPointSized(defaults))
        #expect(PersonalViewMode.current(scale: .actualSize, pointSized: false) == .nativePixels)
        PersonalViewMode.actualSize.apply(defaults: defaults)
        #expect(PersonalDisplayScale.isPointSized(defaults))
        PersonalViewMode.fit.apply(defaults: defaults)
        #expect(defaults.string(forKey: RemoteDisplayScale.storageKey) == RemoteDisplayScale.fit.rawValue)
        #expect(PersonalViewMode.current(scale: .fit, pointSized: false) == .fit)
    }
}
