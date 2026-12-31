import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// Keeps a shared Mac reachable: a sleeping Mac answers nobody, and App Nap
/// would delay the keepalives of an app in the background.
enum HostPower {
    /// The screen may turn off while nobody is connected.
    static func activity(for phase: MacHostingModel.Phase) -> ProcessInfo.ActivityOptions? {
        switch phase {
        case .off, .failed: nil
        case .registering, .ready: .userInitiated
        case .awaitingApproval, .sharing: [.userInitiated, .idleDisplaySleepDisabled]
        }
    }

    /// Turns a sleeping display on and waits until it can be captured.
    static func wakeDisplay() async {
        guard CGDisplayIsAsleep(CGMainDisplayID()) != 0 else { return }
        var assertion = IOPMAssertionID(0)
        IOPMAssertionDeclareUserActivity("MacViewer incoming connection" as CFString, kIOPMUserActiveLocal, &assertion)
        for _ in 0..<50 where CGDisplayIsAsleep(CGMainDisplayID()) != 0 { try? await Task.sleep(seconds: 0.1) }
    }
}
