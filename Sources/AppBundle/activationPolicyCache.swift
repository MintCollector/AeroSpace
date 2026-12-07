import AppKit

/// Fork: `NSRunningApplication.activationPolicy` asks LaunchServices over XPC on every read. A refresh reads it for every
/// running app, which was most of a refresh's main-thread time once the stacktrace cost was gone. An app's policy rarely
/// changes, so each answer is kept until the app launches, quits or comes to the front, and at most `maxAge` in any case
/// (an app that changes its policy without any of those is seen within that)
struct ActivationPolicyCache {
    static let maxAge: TimeInterval = 10

    private var policies: [pid_t: NSApplication.ActivationPolicy] = [:]
    private var filledAt: Date = .distantPast

    mutating func policy(pid: pid_t, now: Date = Date(), read: () -> NSApplication.ActivationPolicy) -> NSApplication.ActivationPolicy {
        if now.timeIntervalSince(filledAt) > Self.maxAge {
            policies = [:]
            filledAt = now
        }
        if pid <= 0 { return read() } // Apps reported with an invalid pid would share one entry
        if let known = policies[pid] { return known }
        let policy = read()
        policies[pid] = policy
        return policy
    }

    mutating func forget(pid: pid_t) { policies[pid] = nil }
}

@MainActor private var activationPolicyCache = ActivationPolicyCache()

extension NSRunningApplication {
    /// `activationPolicy` without an XPC round trip per read. See ActivationPolicyCache
    @MainActor var cachedActivationPolicy: NSApplication.ActivationPolicy {
        activationPolicyCache.policy(pid: processIdentifier) { activationPolicy }
    }
}

/// An app launched, quit or came to the front: its policy may be new
@MainActor func forgetCachedActivationPolicy(pid: pid_t) { activationPolicyCache.forget(pid: pid) }
