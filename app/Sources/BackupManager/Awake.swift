import Foundation
import IOKit.pwr_mgt

/// Keeps the Mac from going to sleep while long checks run (checksums, surface read, scans…), so the
/// drives stay powered. Released as soon as no such check is running.
enum Awake {
    private static var assertion: IOPMAssertionID = 0
    private static let lock = NSLock()

    static func hold(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        if on && assertion == 0 {
            var id: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "Backup Manager is reading a drive" as CFString, &id) == kIOReturnSuccess { assertion = id }
        } else if !on && assertion != 0 {
            IOPMAssertionRelease(assertion); assertion = 0
        }
    }
}
