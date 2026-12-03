@testable import AppBundle
import Common
import Foundation
import Testing

private let testAppId = "bobko.AeroSpace.test-app"

@MainActor
@Suite(.serializedGlobally)
final class WindowExpectationTest {
    init() {
        setUpWorkspacesForTests()
        resetFocusCacheState()
    }

    private var appMatcher: LegacyWindowDetectedCallbackMatcher {
        LegacyWindowDetectedCallbackMatcher(appId: testAppId)
    }

    private func commands(_ raw: String) -> Shell<any Command> {
        parseCommand(raw, allowExecAndForget: true, allowEval: false).cmdOrNil!
    }

    private func moveRule(to workspace: String) -> WindowDetectedCallback {
        WindowDetectedCallback(matcher: .legacy(appMatcher), rawRun: commands("move-node-to-workspace \(workspace)"))
    }

    /// Focused window 1 on this test's workspace; returns that workspace.
    private func setUpFocusedWindow() -> Workspace {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        return workspace
    }

    @Test func testClaimsWindowAndRunsCommands() async {
        let workspace = setUpFocusedWindow()
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 10)
        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)

        await runOnWindowDetected(ifConventional: detected)

        assertEquals(detected.nodeWorkspace?.name, "X")
        assertEquals(globalFocus.windowOrNil?.windowId, 1)
        assertEquals(noFocusSuppression[2]?.restoreWindowId, 1)
        assertEquals(pendingWindowExpectations.isEmpty, true)
    }

    @Test func testReplacesConfigRules() async {
        let workspace = setUpFocusedWindow()
        config.onWindowDetected = [moveRule(to: "Y")]
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 10)
        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)

        await runOnWindowDetected(ifConventional: detected)

        assertEquals(detected.nodeWorkspace?.name, "X")
    }

    @Test func testOneShot() async {
        let workspace = setUpFocusedWindow()
        config.onWindowDetected = [moveRule(to: "Y")]
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 10)
        let claimed = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        await runOnWindowDetected(ifConventional: claimed)
        let next = TestWindow.new(id: 3, parent: workspace.rootTilingContainer)

        await runOnWindowDetected(ifConventional: next)

        assertEquals(claimed.nodeWorkspace?.name, "X")
        assertEquals(next.nodeWorkspace?.name, "Y")
    }

    @Test func testNonMatchingWindowPassesThrough() async {
        let workspace = setUpFocusedWindow()
        config.onWindowDetected = [moveRule(to: "Y")]
        armWindowExpectation(
            matcher: LegacyWindowDetectedCallbackMatcher(appId: "com.other"),
            commands: commands("move-node-to-workspace X"),
            timeout: 10,
        )
        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)

        await runOnWindowDetected(ifConventional: detected)

        assertEquals(detected.nodeWorkspace?.name, "Y")
        assertEquals(pendingWindowExpectations.count, 1)
    }

    @Test func testTitleCondition() async {
        let workspace = setUpFocusedWindow()
        let matcher = LegacyWindowDetectedCallbackMatcher(appId: testAppId, windowTitleRegexSubstring: CaseInsensitiveRegex.new("PR #23").getOrDie())
        armWindowExpectation(matcher: matcher, commands: commands("move-node-to-workspace X"), timeout: 10)
        let inbox = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, title: "inbox")
        await runOnWindowDetected(ifConventional: inbox)
        let pr = TestWindow.new(id: 3, parent: workspace.rootTilingContainer, title: "Fix — PR #23")

        await runOnWindowDetected(ifConventional: pr)

        assertEquals(inbox.nodeWorkspace?.name, workspace.name)
        assertEquals(pr.nodeWorkspace?.name, "X")
        assertEquals(pendingWindowExpectations.isEmpty, true)
    }

    @Test func testFifo() async {
        let workspace = setUpFocusedWindow()
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 10)
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace Z"), timeout: 10)
        let first = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        await runOnWindowDetected(ifConventional: first)
        let second = TestWindow.new(id: 3, parent: workspace.rootTilingContainer)

        await runOnWindowDetected(ifConventional: second)

        assertEquals(first.nodeWorkspace?.name, "X")
        assertEquals(second.nodeWorkspace?.name, "Z")
    }

    @Test func testExpiredExpectationIsDroppedAndDoesNotClaim() async {
        let workspace = setUpFocusedWindow()
        let t0 = Date()
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 1, now: t0)
        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)

        let taken = await takeWindowExpectation(for: detected, now: t0.addingTimeInterval(2))

        assertEquals(taken == nil, true)
        assertEquals(pendingWindowExpectations.isEmpty, true)
    }

    @Test func testPreArmDoesNotConsume() {
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 10)

        assertEquals(preArmWindowExpectations(windowId: 9, pid: 1, appBundleId: testAppId, appName: nil), true)

        assertEquals(noFocusSuppression[9] != nil, true)
        assertEquals(pendingWindowExpectations.count, 1)
    }

    @Test func testPreArmWithTitleOnlyExpectation() {
        let matcher = LegacyWindowDetectedCallbackMatcher(windowTitleRegexSubstring: CaseInsensitiveRegex.new("PR #23").getOrDie())
        armWindowExpectation(matcher: matcher, commands: commands("move-node-to-workspace X"), timeout: 10)

        assertEquals(preArmWindowExpectations(windowId: 9, pid: 1, appBundleId: "com.anything", appName: nil), true)

        assertEquals(noFocusSuppression[9] != nil, true)
        assertEquals(pendingWindowExpectations.count, 1)
    }

    @Test func testPreArmIgnoresNonMatchingApp() {
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 10)

        assertEquals(preArmWindowExpectations(windowId: 9, pid: 1, appBundleId: "com.other", appName: nil), false)

        assertEquals(noFocusSuppression[9] == nil, true)
    }

    // MARK: - App activation guard

    private func armExpectingOtherApp(now: Date = Date(), timeout: TimeInterval = 10) {
        armWindowExpectation(
            matcher: LegacyWindowDetectedCallbackMatcher(appId: "com.expected"),
            commands: commands("move-node-to-workspace X"),
            timeout: timeout,
            now: now,
        )
    }

    @Test func testActivationOfExpectedAppBouncesBack() {
        _ = setUpFocusedWindow()
        armExpectingOtherApp()

        assertEquals(bounceExpectedAppActivation(pid: 42, appBundleId: "com.expected", appName: nil), true)

        assertEquals((TestApp.shared.focusedWindow as? TestWindow)?.windowId, 1) // Native focus pushed back
        assertEquals(pendingWindowExpectations.count, 1) // Doesn't consume
    }

    @Test func testActivationOfOtherAppIsLeftAlone() {
        _ = setUpFocusedWindow()
        armExpectingOtherApp()

        assertEquals(bounceExpectedAppActivation(pid: 42, appBundleId: "com.other", appName: nil), false)
    }

    @Test func testTitleOnlyExpectationDoesNotGuardActivation() {
        _ = setUpFocusedWindow()
        let matcher = LegacyWindowDetectedCallbackMatcher(windowTitleRegexSubstring: CaseInsensitiveRegex.new("PR #23").getOrDie())
        armWindowExpectation(matcher: matcher, commands: commands("move-node-to-workspace X"), timeout: 10)

        assertEquals(bounceExpectedAppActivation(pid: 42, appBundleId: "com.anything", appName: nil), false)
    }

    @Test func testActivationWithSuppressionEntryIsLeftToFastBounce() {
        _ = setUpFocusedWindow()
        armExpectingOtherApp()
        assertEquals(preArmWindowExpectations(windowId: 9, pid: 42, appBundleId: "com.expected", appName: nil), true)

        assertEquals(bounceExpectedAppActivation(pid: 42, appBundleId: "com.expected", appName: nil), false)
    }

    @Test func testActivationOfFocusedAppIsLeftAlone() {
        _ = setUpFocusedWindow() // The focused window belongs to TestApp
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 10)

        assertEquals(bounceExpectedAppActivation(pid: TestApp.shared.pid, appBundleId: testAppId, appName: nil), false)
    }

    @Test func testActivationAfterExpiryIsLeftAlone() {
        _ = setUpFocusedWindow()
        let t0 = Date()
        armExpectingOtherApp(now: t0, timeout: 1)

        assertEquals(bounceExpectedAppActivation(pid: 42, appBundleId: "com.expected", appName: nil, now: t0.addingTimeInterval(2)), false)
    }

    // MARK: - --focus

    @Test func testFocusModeMovesThenFocuses() async {
        let workspace = setUpFocusedWindow()
        config.onWindowDetected = [moveRule(to: "Y")]
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 10, takeFocus: true)
        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)

        await runOnWindowDetected(ifConventional: detected)

        assertEquals(detected.nodeWorkspace?.name, "X") // Placed by the expectation, not the rule
        assertEquals(globalFocus.windowOrNil?.windowId, 2)
        assertEquals(globalFocus.workspace.name, "X")
        assertEquals(noFocusSuppression[2] == nil, true)
        assertEquals(pendingWindowExpectations.isEmpty, true)
    }

    @Test func testFocusModeClearsShieldPreArmedForAnotherExpectation() async {
        let workspace = setUpFocusedWindow()
        let otherTitle = LegacyWindowDetectedCallbackMatcher(appId: testAppId, windowTitleRegexSubstring: CaseInsensitiveRegex.new("never").getOrDie())
        armWindowExpectation(matcher: otherTitle, commands: commands("move-node-to-workspace Z"), timeout: 10)
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 10, takeFocus: true)
        assertEquals(preArmWindowExpectations(windowId: 2, pid: TestApp.shared.pid, appBundleId: testAppId, appName: nil), true)
        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)

        await runOnWindowDetected(ifConventional: detected)

        assertEquals(detected.nodeWorkspace?.name, "X")
        assertEquals(globalFocus.windowOrNil?.windowId, 2)
        assertEquals(noFocusSuppression[2] == nil, true)
        assertEquals(pendingWindowExpectations.count, 1) // The title-conditioned one is still waiting
    }

    @Test func testFocusModeDoesNotPreArm() {
        armWindowExpectation(matcher: appMatcher, commands: commands("move-node-to-workspace X"), timeout: 10, takeFocus: true)

        assertEquals(preArmWindowExpectations(windowId: 9, pid: 1, appBundleId: testAppId, appName: nil), false)

        assertEquals(noFocusSuppression[9] == nil, true)
    }

    @Test func testFocusModeDoesNotGuardActivation() {
        _ = setUpFocusedWindow()
        armWindowExpectation(
            matcher: LegacyWindowDetectedCallbackMatcher(appId: "com.expected"),
            commands: commands("move-node-to-workspace X"),
            timeout: 10,
            takeFocus: true,
        )

        assertEquals(bounceExpectedAppActivation(pid: 42, appBundleId: "com.expected", appName: nil), false)
    }
}
