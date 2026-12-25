import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac awake while at least one tablet is actively viewing. Without this,
/// the macOS idle display sleep tears down capture (ScreenCaptureKit stops seeing
/// displays while the screen is asleep) and a second monitor would freeze after the
/// normal display-sleep timeout.
final class PowerAssertion {
    private let lock = NSLock()
    private var displayID: IOPMAssertionID = 0
    private var systemID: IOPMAssertionID = 0

    func setActive(_ active: Bool) {
        lock.lock()
        defer { lock.unlock() }

        if active {
            guard displayID == 0, systemID == 0 else { return }
            let reason = "SecondScreen: active viewer connected" as CFString
            let displayStatus = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &displayID)
            let systemStatus = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &systemID)
            if displayStatus != kIOReturnSuccess { displayID = 0 }
            if systemStatus != kIOReturnSuccess { systemID = 0 }
            if displayStatus != kIOReturnSuccess || systemStatus != kIOReturnSuccess {
                Log.shared.warn("power assertion status display=\(displayStatus) system=\(systemStatus)")
            }
        } else {
            if displayID != 0 { IOPMAssertionRelease(displayID); displayID = 0 }
            if systemID != 0 { IOPMAssertionRelease(systemID); systemID = 0 }
        }
    }
}
