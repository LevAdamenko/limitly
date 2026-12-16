import Foundation
import IOKit.pwr_mgt

/// Holds one IOKit power assertion that stops idle system sleep — what
/// `caffeinate -i` does. The display may still sleep and the lid still
/// sleeps the Mac; agents keep running in the background either way.
@MainActor
final class CaffeineController {
    private var assertionID: IOPMAssertionID = 0
    private(set) var isHolding = false

    func setHolding(_ hold: Bool) {
        guard hold != isHolding else { return }
        if hold {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Limitly: keeping the Mac awake for Claude Code / Codex" as CFString,
                &id
            )
            guard result == kIOReturnSuccess else { return }
            assertionID = id
            isHolding = true
        } else {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            isHolding = false
        }
    }

    deinit {
        // The kernel drops a dead process's assertions anyway; this is just tidy.
        if isHolding { IOPMAssertionRelease(assertionID) }
    }
}
