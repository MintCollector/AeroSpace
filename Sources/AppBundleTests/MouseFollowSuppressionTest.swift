@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
final class MouseFollowSuppressionTest {
    init() { setUpWorkspacesForTests() }
    isolated deinit { skipCallbackMoveMouse = false }

    @Test func testNoStampIsNotSuppressed() {
        #expect(!(isMouseFollowSuppressed(stampedAt: nil, now: 1000)))
    }

    @Test func testFreshStampIsSuppressed() {
        #expect(isMouseFollowSuppressed(stampedAt: 1000, now: 1000))
        #expect(isMouseFollowSuppressed(stampedAt: 1000, now: 1000.9))
    }

    @Test func testOldStampIsNotSuppressed() {
        #expect(!(isMouseFollowSuppressed(stampedAt: 1000, now: 1001)))
        #expect(!(isMouseFollowSuppressed(stampedAt: 1000, now: 5000)))
    }

    @Test func testFutureStampIsNotSuppressed() {
        #expect(!(isMouseFollowSuppressed(stampedAt: 1001, now: 1000)))
    }

    @Test func testMoveMouseIsANoopWhileSkipped() async {
        skipCallbackMoveMouse = true
        let before = mouseLocation
        let result = await parseCommand("move-mouse monitor-force-center").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(mouseLocation, before)
    }
}
