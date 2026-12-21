import Foundation
import Testing
@testable import UltraViewerProtocol

/// The real host session against a simulated viewer behind a slow relay. The
/// viewer decodes with the real renderer, which rejects any gap in the frame
/// numbers, and acknowledges each frame like the Windows viewer.
private actor SlowRelayViewer {
    static let delay: TimeInterval = 0.09

    let host = UltraViewerHostSession()
    private let down = AsyncStream<(Data, UInt64)>.makeStream()
    private let up = AsyncStream<(Data, UInt64)>.makeStream()
    private var renderer: ModernScreenRenderer?
    private var tasks: [Task<Void, Never>] = []
    private var screen: HostedScreenFrame
    private var animate: (@Sendable (Int) -> HostedScreenFrame)?
    private var captures = 0
    private(set) var pixels = Data()
    private(set) var framesSent = 0
    private(set) var framesShown = 0
    private(set) var frameTimes: [UInt64] = []
    private(set) var inputTimes: [UInt64] = []
    private(set) var failures: [String] = []
    private var onInput: (@Sendable () -> HostedScreenFrame)?

    init(screen: HostedScreenFrame) { self.screen = screen }

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    private static func deliver(_ stream: AsyncStream<(Data, UInt64)>,
                                _ body: @escaping @Sendable (Data) async -> Void) -> Task<Void, Never> {
        Task {
            for await (data, due) in stream {
                let time = now()
                if due > time { try? await Task.sleep(nanoseconds: due - time) }
                await body(data)
            }
        }
    }

    func connect() async throws {
        let registration = ClientRegistration.Request(
            deviceIdentity: "0123456789ABCDEF0123456789ABCDEF", password: "test-pass",
            localAddress: try RelayIPv4Address("192.0.2.10"), computerNameUTF8Base64: "TWFj", clientVersion: "6.6.124",
            macAddress: "001122334455", diskIdentity: "disk", operatingSystem: "synthetic-os", installerReferral: 0,
            customPassword: "", usesProxy: false, quickSupportMetadata: "", userNameWireValue: "test",
            activeSessionID: 1, processSessionID: 2, preferredIDText: "0", referralIDText: "0", automaticUpdate: -1,
            systemFolderCreationTicks: "0", programFilesCreationTicks: "0", systemVolumeInformationCreationTicks: "0",
            licenseContext1: "", licenseContext2: "", captchaToken: "")
        let events = await host.startLoopback(registration: registration) { [weak self] in await self?.hostSent($0) }
        tasks.append(Self.deliver(down.stream) { [weak self] in await self?.viewerReceived($0) })
        tasks.append(Self.deliver(up.stream) { [weak self] payload in
            guard let self else { return }
            do { try await self.host.receiveLoopback(payload) } catch { await self.fail(error) }
        })
        tasks.append(Task { [weak self] in
            do { for try await event in events { await self?.handle(event) } } catch { await self?.fail(error) }
        })
        let login = ["login", "12345678", "c10f3394b41ec5b86060e0285e0dd306", "1920", "1080", "7", "15", "15",
                     "30", "16", "111222333", "Viewer", "1", "85347ba7a403ffed52d311b7c5b6b549",
                     "S-1-5-21-1-2-3-1001", "connection-key", "2", "45", "0", "0", "", "6.2.62", "0"]
        viewerSend(Data(login.joined(separator: ":").utf8))
        for _ in 0..<500 where framesShown == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(framesShown > 0)
    }

    func close() async {
        for task in tasks { task.cancel() }
        down.continuation.finish(); up.continuation.finish()
        await host.stop()
    }

    func startAnimating(_ frame: @escaping @Sendable (Int) -> HostedScreenFrame) { animate = frame }
    func stopAnimating() { animate = nil }
    func changeScreenOnInput(_ frame: @escaping @Sendable () -> HostedScreenFrame) { onInput = frame }
    var currentScreen: HostedScreenFrame { screen }
    func viewerSend(_ payload: Data) { up.continuation.yield((payload, Self.now() + UInt64(Self.delay * 1e9))) }

    private func fail(_ error: any Error) { if !(error is CancellationError) { failures.append("\(error)") } }

    private func hostSent(_ payload: Data) {
        if (try? MultipartPayload.decode(payload))?.first == Data([1]) {
            framesSent += 1
            frameTimes.append(Self.now())
        }
        down.continuation.yield((payload, Self.now() + UInt64(Self.delay * 1e9)))
    }

    private func viewerReceived(_ payload: Data) {
        do {
            let parts = try MultipartPayload.decode(payload)
            switch parts.first {
            case Data([0]):
                let start = try ModernScreenInitialization.decode(parts: parts)
                renderer = try ModernScreenRenderer(width: start.width, height: start.height, displayColors: 2,
                                                    lastFrameNumber: ModernScreenRenderer.resetFrameNumber)
                viewerSend(Data("17".utf8))
            case Data([1]):
                guard let renderer else { failures.append("frame before initialization"); return }
                pixels = try renderer.apply(ModernScreenFrameMessage.decode(parts: parts)).bgrPixels
                framesShown += 1
                viewerSend(Data("18".utf8))
            default: break
            }
        } catch { fail(error) }
    }

    private func handle(_ event: UltraViewerHostSession.Event) async {
        do {
            switch event {
            case let .request(request): try await host.approve(request.id, firstFrame: screen, allowsControl: true)
            case let .captureRequested(ticket):
                Task {
                    try? await Task.sleep(nanoseconds: 15_000_000) // a real capture takes time
                    if let animate { captures += 1; screen = animate(captures) }
                    do { try await host.submitFrame(screen, ticket: ticket) } catch { fail(error) }
                }
            case .input:
                inputTimes.append(Self.now())
                if let onInput { screen = onInput() }
            default: break
            }
        } catch { fail(error) }
    }
}

private func solidFrame(_ value: Int, width: Int = 160, height: Int = 90) -> HostedScreenFrame {
    let word = UInt16(truncatingIfNeeded: value &* 73 &+ 5) & 0x7fff
    var pixels = Data(capacity: width * height * 2)
    for _ in 0..<(width * height) { pixels.append(UInt8(word & 0xff)); pixels.append(UInt8(word >> 8)) }
    return HostedScreenFrame(width: width, height: height, rgb555BottomUp: pixels)
}

private func noiseFrame(_ seed: Int, width: Int = 480, height: Int = 320) -> HostedScreenFrame {
    var state = UInt64(seed &* 7919 &+ 1)
    var pixels = Data(count: width * height * 2)
    pixels.withUnsafeMutableBytes { bytes in
        for index in bytes.indices {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            bytes[index] = UInt8(truncatingIfNeeded: state >> 40) & (index % 2 == 1 ? 0x7f : 0xff)
        }
    }
    return HostedScreenFrame(width: width, height: height, rgb555BottomUp: pixels)
}

private func bgr(_ frame: HostedScreenFrame) throws -> Data {
    let renderer = try ModernScreenRenderer(width: frame.width, height: frame.height, displayColors: 2, lastFrameNumber: 0)
    let parts = try MultipartPayload.decode(HostedScreenMessage.fullFrame(frame, sequence: 1))
    return try renderer.apply(ModernScreenFrameMessage.decode(parts: parts)).bgrPixels
}

@Suite(.serialized) struct HostSessionLatencyTests {
    @Test func movingScreenIsNotLimitedToOneFramePerRoundTrip() async throws {
        let viewer = SlowRelayViewer(screen: solidFrame(0))
        try await viewer.connect()
        let before = await viewer.framesShown
        await viewer.startAnimating { solidFrame($0) }
        let started = SlowRelayViewer.now()
        try await Task.sleep(nanoseconds: 2_500_000_000)
        let shown = await viewer.framesShown - before
        let elapsed = Double(SlowRelayViewer.now() - started) / 1e9
        print("host latency test: \(String(format: "%.1f", Double(shown) / elapsed)) frames/s")
        // One frame per round trip can never show more than this.
        #expect(Double(shown) > 1.5 * elapsed / (2 * SlowRelayViewer.delay))
        await viewer.stopAnimating()
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(await viewer.pixels == (try bgr(await viewer.currentScreen)))
        #expect(await viewer.failures.isEmpty)
        await viewer.close()
    }

    @Test func largeFramesStillWaitForTheViewer() async throws {
        let viewer = SlowRelayViewer(screen: noiseFrame(0))
        try await viewer.connect()
        await viewer.startAnimating { noiseFrame($0) }
        let first = await viewer.framesSent
        let started = SlowRelayViewer.now()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let sent = await viewer.framesSent - first
        let elapsed = Double(SlowRelayViewer.now() - started) / 1e9
        #expect(sent > 0)
        #expect(Double(sent) <= elapsed / (2 * SlowRelayViewer.delay) + 1)
        #expect(await viewer.failures.isEmpty)
        await viewer.close()
    }

    @Test func resultOfAClickDoesNotWaitForTheIdleCheck() async throws {
        let viewer = SlowRelayViewer(screen: solidFrame(0))
        try await viewer.connect()
        var waits: [Double] = []
        for step in 1...5 {
            // Different points of the idle interval, after the input burst ends.
            try await Task.sleep(nanoseconds: 1_000_000_000 + UInt64(step) * 47_000_000)
            await viewer.changeScreenOnInput { solidFrame(step) }
            let frames = await viewer.frameTimes.count
            await viewer.viewerSend(Data("8|||513|||10|||10".utf8))
            for _ in 0..<200 where await viewer.frameTimes.count == frames { try await Task.sleep(nanoseconds: 5_000_000) }
            let input = try #require(await viewer.inputTimes.last)
            let frame = try #require(await viewer.frameTimes.last)
            waits.append(frame > input ? Double(frame - input) / 1e9 : 1)
        }
        print("host latency test: input to frame \(waits.map { Int($0 * 1000) }) ms")
        #expect(waits.sorted()[3] < 0.11)
        #expect(await viewer.failures.isEmpty)
        await viewer.close()
    }

    @Test func pointerKeepsMovingWhileTheMouseMoves() async throws {
        let viewer = SlowRelayViewer(screen: solidFrame(0))
        try await viewer.connect()
        let started = SlowRelayViewer.now()
        var last = started
        for x in 0..<150 {
            await viewer.viewerSend(Data("8|||512|||\(x)|||5".utf8))
            try await Task.sleep(nanoseconds: 3_000_000)
            last = SlowRelayViewer.now()
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let during = await viewer.inputTimes.filter { $0 < last }.count
        print("host latency test: \(during) pointer positions while moving for \((last - started) / 1_000_000) ms")
        #expect(during >= 10)
        await viewer.close()
    }

    @Test func frameWindowCountsFramesAndBytes() {
        var window = HostFrameWindow()
        #expect(window.hasRoom && !window.acknowledged())
        window.sent(bytes: 10_000_000)
        #expect(!window.hasRoom)
        #expect(window.acknowledged() && window.isEmpty)
        for _ in 0..<HostFrameWindow.maximumFrames { #expect(window.hasRoom); window.sent(bytes: 1_000) }
        #expect(!window.hasRoom)
        #expect(window.acknowledged() && window.hasRoom)
    }
}
