import Foundation

// aero-helper writes `mouse-follow-suppressed-at` (epoch seconds) to the `com.apple.aerospace`
// defaults right before it acts on a click in its own UI (side panel, overview, accordion strip,
// hidden floats). For a short while after, the `move-mouse` commands that `on-focus-changed` and
// `on-focused-monitor-changed` run are skipped, so a click there never moves the mouse.
// `move-mouse` run any other way (a key binding, the CLI) is unaffected.

let mouseFollowSuppressionDomain = "com.apple.aerospace"
let mouseFollowSuppressedAtKey = "mouse-follow-suppressed-at"
let mouseFollowSuppressionWindow: TimeInterval = 1.0

func isMouseFollowSuppressed(stampedAt stamp: Double?, now: Double) -> Bool {
    guard let stamp else { return false }
    let age = now - stamp
    return age >= 0 && age < mouseFollowSuppressionWindow
}

/// True while the focus-change callbacks run right after an aero-helper click
@MainActor var skipCallbackMoveMouse = false

@MainActor func readMouseFollowSuppressed() -> Bool {
    let domain = mouseFollowSuppressionDomain as CFString
    CFPreferencesAppSynchronize(domain) // another process wrote it: drop our cached copy
    let stamp = (CFPreferencesCopyAppValue(mouseFollowSuppressedAtKey as CFString, domain) as? NSNumber)?.doubleValue
    return isMouseFollowSuppressed(stampedAt: stamp, now: Date().timeIntervalSince1970)
}
