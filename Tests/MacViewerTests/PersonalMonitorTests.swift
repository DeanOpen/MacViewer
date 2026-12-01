import AppKit
import Foundation
import Testing
@testable import UltraViewerProtocol
@testable import MacViewer

@MainActor
struct PersonalMonitorTests {
    @Test("Independent monitor crops retain every corner with negative desktop origins")
    func independentCrops() throws {
        let image = try image()
        let info = try info()
        let first = PersonalMonitorPresentation(index: 1)
        let second = PersonalMonitorPresentation(index: 2)
        first.show(image: image, info: info)
        second.show(image: image, info: info)
        #expect(first.region == ScreenRegion(x: 0, y: 0, width: 2, height: 2))
        #expect(second.region == ScreenRegion(x: 2, y: 2, width: 2, height: 2))
        #expect(first.size == CGSize(width: 2, height: 2))
        #expect(second.size == CGSize(width: 2, height: 2))
        // The two feeds must never overwrite each other's attached NSView.
        #expect(first.feed !== second.feed)
        #expect(first.feed.image?.width == 2)
        #expect(second.feed.image?.height == 2)
        first.show(image: nil, info: info)
        #expect(first.feed.image == nil)
        #expect(second.feed.image != nil)
    }

    @Test("Mouse buttons and double clicks use their own monitor offset, never the main tab")
    func inputs() {
        let region = ScreenRegion(x: 1920, y: 1080, width: 2560, height: 1440)
        #expect(PersonalMonitorPresentation.translated(.pointerMoved(x: 2559, y: 1439), region: region)
                == .pointerMoved(x: 4479, y: 2519))
        #expect(PersonalMonitorPresentation.translated(.pointerButton(button: 1, pressed: true, x: 0, y: 0), region: region)
                == .pointerButton(button: 1, pressed: true, x: 1920, y: 1080))
        #expect(PersonalMonitorPresentation.translated(.doubleClick(button: 0, x: 1, y: 2), region: region)
                == .doubleClick(button: 0, x: 1921, y: 1082))
        #expect(PersonalMonitorPresentation.translated(.pointerMoved(x: -1, y: 0), region: region) == nil)
        #expect(PersonalMonitorPresentation.translated(.pointerMoved(x: 2560, y: 0), region: region) == nil)
        #expect(PersonalMonitorPresentation.translated(.scroll(deltaX: 0, deltaY: 1), region: nil) == nil)
        #expect(PersonalMonitorPresentation.translated(.text("Việt"), region: nil) == nil)
        #expect(PersonalMonitorPresentation.translated(.releaseAll, region: nil) == .releaseAll)
    }

    @Test("A removed or out-of-bounds monitor clears the image and rejects input")
    func unavailableMonitor() throws {
        let presentation = PersonalMonitorPresentation(index: 2)
        let info = try info()
        presentation.show(image: try image(), info: info)
        #expect(presentation.region != nil)
        presentation.show(image: try image(width: 2, height: 2), info: info)
        #expect(presentation.region == nil)
        #expect(presentation.size == nil)
        #expect(presentation.feed.image == nil)
        var removed = info
        removed.monitors.removeLast()
        presentation.show(image: try image(), info: removed)
        #expect(presentation.feed.image == nil)
    }

    @Test("Cursor projection removes virtual origin and monitor offset exactly once")
    func cursorProjection() throws {
        let presentation = PersonalMonitorPresentation(index: 2)
        let info = try info()
        let image = try image()
        presentation.show(image: image, info: info)
        let snapshot = RemoteCursorPresenter.Snapshot(image: image, hotSpot: .zero,
                                                     position: CGPoint(x: 1, y: 1), isFallback: false)
        presentation.showCursor(snapshot, info: info)
        #expect(presentation.feed.cursor?.position == CGPoint(x: 1, y: 1))
        presentation.showCursor(nil, info: info)
        #expect(presentation.feed.cursor == nil)
    }

    @Test("Window placement stays inside Retina and external display work areas")
    func placement() {
        for area in [CGRect(x: 0, y: 0, width: 1728, height: 1079),
                     CGRect(x: -124, y: 1117, width: 1920, height: 1055)] {
            for slot in 0..<10 {
                let frame = PersonalMonitorWindows.placement(in: area, slot: slot)
                #expect(area.contains(frame))
                #expect(frame.width > 0 && frame.height > 0)
            }
        }
    }

    @Test("Two fit windows share one connection, reopen without duplicates, and close on disconnect")
    func lifecycle() async throws {
        _ = NSApplication.shared
        let adapter = PersonalTestAdapter()
        let suite = "MacViewer.PersonalTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(adapter: adapter, defaults: defaults, credentials: PersonalTestCredentials())
        defer { model.disconnect(); model.monitorWindows.closeAll() }
        model.partnerID = "123456789"
        model.password = "test"
        model.connect()
        try await settle { adapter.events != nil }
        adapter.events?.yield(.connected(try info()))
        adapter.events?.yield(.frame(RemoteScreenFrame(image: try image())))
        try await settle { model.frame != nil }
        model.selectMonitor(1)
        model.monitorWindows.openMonitor(2)
        #expect(model.monitorWindows.openCount == 1)
        model.monitorWindows.openMonitor(2)
        #expect(model.monitorWindows.openCount == 1)
        model.monitorWindows.openAll()
        #expect(model.monitorWindows.openCount == 2)
        #expect(model.selectedMonitor == 1)
        model.monitorWindows.openAll()
        #expect(model.monitorWindows.openCount == 2)
        #expect(adapter.connections == 1)
        // Canvas input bypasses the selected main-tab crop and retains ⌘→Ctrl.
        model.sendCanvasInput(.pointerMoved(x: 3, y: 3))
        try await settle { adapter.inputs.contains(.pointerMoved(x: 3, y: 3)) }
        model.disconnect()
        #expect(model.monitorWindows.openCount == 0)
    }

    @Test("Only a double click on titlebar space fills the window; remote image clicks stay remote")
    func titlebarHitTesting() {
        #expect(PersonalWindowFit.titlebarDoubleClick(clickCount: 2, point: CGPoint(x: 200, y: 785),
            contentHeight: 800, titlebarHeight: 40, isControl: false))
        #expect(!PersonalWindowFit.titlebarDoubleClick(clickCount: 1, point: CGPoint(x: 200, y: 785),
            contentHeight: 800, titlebarHeight: 40, isControl: false))
        #expect(!PersonalWindowFit.titlebarDoubleClick(clickCount: 2, point: CGPoint(x: 200, y: 400),
            contentHeight: 800, titlebarHeight: 40, isControl: false))
        #expect(!PersonalWindowFit.titlebarDoubleClick(clickCount: 2, point: CGPoint(x: 40, y: 785),
            contentHeight: 800, titlebarHeight: 40, isControl: false))
        #expect(!PersonalWindowFit.titlebarDoubleClick(clickCount: 2, point: CGPoint(x: 200, y: 785),
            contentHeight: 800, titlebarHeight: 40, isControl: true))
    }

    @Test("Filling a window uses its display work area and sets remote scaling to fit")
    func titlebarFill() throws {
        _ = NSApplication.shared
        let suite = "MacViewer.WindowFit.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(RemoteDisplayScale.actualSize.rawValue, forKey: RemoteDisplayScale.storageKey)
        let window = NSWindow(contentRect: CGRect(x: 200, y: 200, width: 600, height: 400),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let screen = try #require(window.screen)
        PersonalWindowFit.fill(window, defaults: defaults)
        #expect(window.frame == screen.visibleFrame)
        #expect(defaults.string(forKey: RemoteDisplayScale.storageKey) == RemoteDisplayScale.fit.rawValue)
    }

    private func settle(_ predicate: () -> Bool) async throws {
        for _ in 0..<2000 {
            if predicate() { return }
            await Task.yield()
        }
        try #require(predicate())
    }

    private func info() throws -> RemoteSessionInfo {
        let monitors = try RemoteControlCommands.monitors(from: Data("-2:-2:0:0|0:0:2:2|".utf8))
        return RemoteSessionInfo(partnerID: "123456789", allowsRemoteInput: true,
                                 monitors: monitors, virtualLeft: -2, virtualTop: -2)
    }

    private func image(width: Int = 4, height: Int = 4) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height,
                                            bitsPerComponent: 8, bytesPerRow: width * 4,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try #require(context.makeImage())
    }
}

@MainActor
private final class PersonalTestAdapter: MacViewerSessionAdapter {
    var availability: SessionAvailability { .available }
    var connections = 0
    var events: AsyncThrowingStream<RemoteSessionEvent, Error>.Continuation?
    var inputs: [RemoteInput] = []
    func connect(partnerID: String, password: String) async throws -> AsyncThrowingStream<RemoteSessionEvent, Error> {
        connections += 1
        let pair = AsyncThrowingStream<RemoteSessionEvent, Error>.makeStream()
        events = pair.continuation
        return pair.stream
    }
    func send(_ input: RemoteInput) async throws { inputs.append(input) }
    func disconnect() { events?.finish() }
}

private struct PersonalTestCredentials: PartnerCredentialStore {
    func password(forID identifier: String) throws -> String? { nil }
    func store(password: String, forID identifier: String) throws {}
    func remove(forID identifier: String) throws {}
    func removeAll() throws {}
}
