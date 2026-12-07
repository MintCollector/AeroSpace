@testable import AppBundle
import AppKit
import Testing

@Suite struct ActivationPolicyCacheTest {
    @Test func testReadsEachAppOnce() {
        var cache = ActivationPolicyCache()
        var reads = 0
        let now = Date()
        for _ in 1 ... 3 {
            #expect(cache.policy(pid: 42, now: now) { reads += 1; return .regular } == .regular)
        }
        #expect(reads == 1)
    }

    @Test func testForgottenAppIsReadAgain() {
        var cache = ActivationPolicyCache()
        let now = Date()
        _ = cache.policy(pid: 42, now: now) { .regular }
        cache.forget(pid: 42)
        #expect(cache.policy(pid: 42, now: now) { .accessory } == .accessory)
    }

    @Test func testEverythingIsReadAgainAfterMaxAge() {
        var cache = ActivationPolicyCache()
        let now = Date()
        _ = cache.policy(pid: 42, now: now) { .regular }
        let later = now.addingTimeInterval(ActivationPolicyCache.maxAge + 1)
        #expect(cache.policy(pid: 42, now: later) { .accessory } == .accessory)
    }

    @Test func testInvalidPidIsNeverCached() {
        var cache = ActivationPolicyCache()
        let now = Date()
        _ = cache.policy(pid: -1, now: now) { .regular }
        #expect(cache.policy(pid: -1, now: now) { .accessory } == .accessory)
    }
}
