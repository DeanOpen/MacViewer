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
