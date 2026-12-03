@testable import AppBundle
import Common
import XCTest

@MainActor
final class MouseFollowSuppressionTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }
    override func tearDown() async throws { skipCallbackMoveMouse = false }

    func testNoStampIsNotSuppressed() {
        XCTAssertFalse(isMouseFollowSuppressed(stampedAt: nil, now: 1000))
    }

    func testFreshStampIsSuppressed() {
        XCTAssertTrue(isMouseFollowSuppressed(stampedAt: 1000, now: 1000))
        XCTAssertTrue(isMouseFollowSuppressed(stampedAt: 1000, now: 1000.9))
    }

    func testOldStampIsNotSuppressed() {
        XCTAssertFalse(isMouseFollowSuppressed(stampedAt: 1000, now: 1001))
        XCTAssertFalse(isMouseFollowSuppressed(stampedAt: 1000, now: 5000))
    }

    func testFutureStampIsNotSuppressed() {
        XCTAssertFalse(isMouseFollowSuppressed(stampedAt: 1001, now: 1000))
    }

    func testMoveMouseIsANoopWhileSkipped() async {
        skipCallbackMoveMouse = true
        let before = mouseLocation
        let result = await parseCommand("move-mouse monitor-force-center").cmdOrDie.run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(mouseLocation, before)
    }
}
