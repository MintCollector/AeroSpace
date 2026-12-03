@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
final class ExpectWindowCommandTest {
    init() {
        setUpWorkspacesForTests()
        resetFocusCacheState()
    }

    @Test func testArmsExpectationThatClaimsTheNextWindow() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        let before = Date()

        let result = await parseCommand("expect-window --app-id bobko.AeroSpace.test-app -- 'move-node-to-workspace X'")
            .cmdOrDie.run(.defaultEnv, .emptyStdin)

        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(pendingWindowExpectations.count, 1)
        assertEquals(pendingWindowExpectations.first?.matcher.appIds, ["bobko.AeroSpace.test-app"])
        assertDeadline(pendingWindowExpectations.first?.deadline, isAbout: 10, after: before)

        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        await runOnWindowDetected(ifConventional: detected)

        assertEquals(detected.nodeWorkspace?.name, "X")
        assertEquals(globalFocus.windowOrNil?.windowId, 1)
        assertEquals(pendingWindowExpectations.isEmpty, true)
    }

    @Test func testTimeout() async {
        let before = Date()

        let result = await parseCommand("expect-window --app-id com.x --timeout 3").cmdOrDie.run(.defaultEnv, .emptyStdin)

        assertEquals(result.exitCode.rawValue, 0)
        assertDeadline(pendingWindowExpectations.first?.deadline, isAbout: 3, after: before)
        assertEquals(pendingWindowExpectations.first?.takeFocus, false)
    }

    @Test func testFocusFlagArmsFocusTakingExpectation() async {
        let result = await parseCommand("expect-window --app-id com.x --focus").cmdOrDie.run(.defaultEnv, .emptyStdin)

        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(pendingWindowExpectations.first?.takeFocus, true)
    }

    @Test func testUnparsableCommandArmsNothing() async {
        let result = await parseCommand("expect-window --app-id com.x -- 'no-such-command'").cmdOrDie.run(.defaultEnv, .emptyStdin)

        assertNotEquals(result.exitCode.rawValue, 0)
        assertEquals(result.stderr.count, 1)
        assertEquals(result.stderr.first?.contains("'no-such-command'"), true)
        assertEquals(pendingWindowExpectations.isEmpty, true)
    }

    @Test func testExecAndForgetIsAccepted() async {
        let result = await parseCommand("expect-window --app-id com.x -- 'exec-and-forget true'").cmdOrDie.run(.defaultEnv, .emptyStdin)

        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(pendingWindowExpectations.count, 1)
    }
}

private func assertDeadline(_ deadline: Date?, isAbout seconds: TimeInterval, after start: Date, sourceLocation: SourceLocation = #_sourceLocation) {
    guard let deadline else {
        Issue.record("No pending expectation", sourceLocation: sourceLocation)
        return
    }
    let offset = deadline.timeIntervalSince(start)
    #expect(offset >= seconds && offset < seconds + 1, "deadline is \(offset)s after start, expected ~\(seconds)s", sourceLocation: sourceLocation)
}
