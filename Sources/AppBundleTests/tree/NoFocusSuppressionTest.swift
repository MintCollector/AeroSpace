@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
final class NoFocusSuppressionTest {
    init() {
        setUpWorkspacesForTests()
        resetFocusCacheState()
    }

    private var noFocusRule: WindowDetectedCallback {
        WindowDetectedCallback(matcher: .command(.empty), noFocus: true, rawRun: .empty)
    }

    @Test func testArmRemembersCurrentFocusAsRestoreTarget() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        config.onWindowDetected = [noFocusRule]

        await runOnWindowDetected(ifConventional: detected)

        assertEquals(noFocusSuppression[2]?.restoreWindowId, 1)
        assertEquals(globalFocus.windowOrNil?.windowId, 1) // Arming must not move the focus
    }

    @Test func testArmBouncesImmediatelyWhenDetectedWindowAlreadyStoleFocus() async {
        let workspace = Workspace.get(byName: name)
        let prev = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(prev.focusWindow(), true)
        await checkOnFocusChangedCallbacks_nonCancellable() // Snapshot focus history like a refresh session would
        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        assertEquals(detected.focusWindow(), true) // Activation landed before detection
        await checkOnFocusChangedCallbacks_nonCancellable() // Now prevFocus points to window 1
        config.onWindowDetected = [noFocusRule]

        await runOnWindowDetected(ifConventional: detected)

        assertEquals(noFocusSuppression[2]?.restoreWindowId, 1)
        assertEquals(globalFocus.windowOrNil?.windowId, 1) // Model focus restored
        assertEquals((TestApp.shared.focusedWindow as? TestWindow)?.windowId, 1) // Native focus restored
    }

    @Test func testArmsOnceEvenWithCheckFurtherCallbacks() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        var first = noFocusRule
        first.checkFurtherCallbacks = true
        config.onWindowDetected = [first, noFocusRule]

        await runOnWindowDetected(ifConventional: detected)

        assertEquals(noFocusSuppression.count, 1)
        assertEquals(noFocusSuppression[2]?.restoreWindowId, 1)
    }

    @Test func testRuleWithoutNoFocusDoesNotArm() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        let detected = TestWindow.new(id: 2, parent: workspace.rootTilingContainer)
        config.onWindowDetected = [WindowDetectedCallback(matcher: .command(.empty), rawRun: .empty)]

        await runOnWindowDetected(ifConventional: detected)

        assertEquals(noFocusSuppression.isEmpty, true)
    }

    @Test func testUpdateFocusCacheRefusesAdoptionAndBounces() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        updateFocusCache(focused) // Adopt the initial focus: lastKnown = 1
        let detected = TestWindow.new(id: 2, parent: Workspace.get(byName: "other").rootTilingContainer)
        config.onWindowDetected = [noFocusRule]
        await runOnWindowDetected(ifConventional: detected)

        TestApp.shared.focusedWindow = detected // Simulate the native focus steal
        updateFocusCache(detected)

        assertEquals(globalFocus.windowOrNil?.windowId, 1) // Model focus not adopted
        assertEquals(globalFocus.workspace.name, name) // Visible workspace didn't flip
        assertEquals((TestApp.shared.focusedWindow as? TestWindow)?.windowId, 1) // Native focus bounced back
    }

    @Test func testSuppressionExpiresAfterTtl() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        updateFocusCache(focused)
        let detected = TestWindow.new(id: 2, parent: Workspace.get(byName: "other").rootTilingContainer)
        config.onWindowDetected = [noFocusRule]
        await runOnWindowDetected(ifConventional: detected)

        TestApp.shared.focusedWindow = detected
        updateFocusCache(detected, now: Date().addingTimeInterval(noFocusSuppressionTtl + 0.1))

        assertEquals(globalFocus.windowOrNil?.windowId, 2) // Adopted normally after expiry
        assertEquals(globalFocus.workspace.name, "other")
        assertEquals(noFocusSuppression.isEmpty, true) // Expired entry lazily purged
        assertEquals((TestApp.shared.focusedWindow as? TestWindow)?.windowId, 2) // No bounce
    }

    @Test func testDeadRestoreTargetRefusesAdoptionWithoutBounce() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        updateFocusCache(focused)
        let detected = TestWindow.new(id: 2, parent: Workspace.get(byName: "other").rootTilingContainer)
        config.onWindowDetected = [noFocusRule]
        await runOnWindowDetected(ifConventional: detected)

        focused.unbindFromParent() // Restore target dies while suppression is pending
        TestApp.shared.focusedWindow = detected
        updateFocusCache(detected)

        assertEquals(globalFocus.workspace.name, name) // Adoption still refused: no workspace flip
        assertNil(globalFocus.windowOrNil)
        assertEquals((TestApp.shared.focusedWindow as? TestWindow)?.windowId, 2) // But no bounce either
    }

    @Test func testWindowWithoutNoFocusRuleIsAdoptedNormally() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        updateFocusCache(focused)
        let detected = TestWindow.new(id: 2, parent: Workspace.get(byName: "other").rootTilingContainer)
        config.onWindowDetected = [WindowDetectedCallback(matcher: .command(.empty), rawRun: .empty)]
        await runOnWindowDetected(ifConventional: detected)

        TestApp.shared.focusedWindow = detected
        updateFocusCache(detected)

        assertEquals(globalFocus.windowOrNil?.windowId, 2) // Unchanged legacy behavior
        assertEquals(globalFocus.workspace.name, "other")
    }

    @Test func testFastBounceByWindowId() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        let detected = TestWindow.new(id: 2, parent: Workspace.get(byName: "other").rootTilingContainer)
        config.onWindowDetected = [noFocusRule]
        await runOnWindowDetected(ifConventional: detected)

        TestApp.shared.focusedWindow = detected // Native steal, model not yet aware
        fastBounceNoFocusSuppression(windowId: 2, pid: nil)

        assertEquals((TestApp.shared.focusedWindow as? TestWindow)?.windowId, 1) // Native focus bounced back
        assertEquals(globalFocus.windowOrNil?.windowId, 1) // Model focus untouched
    }

    @Test func testFastBounceByPid() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        let detected = TestWindow.new(id: 2, parent: Workspace.get(byName: "other").rootTilingContainer)
        config.onWindowDetected = [noFocusRule]
        await runOnWindowDetected(ifConventional: detected)

        TestApp.shared.focusedWindow = detected
        fastBounceNoFocusSuppression(windowId: nil, pid: TestApp.shared.pid) // App-activation path

        assertEquals((TestApp.shared.focusedWindow as? TestWindow)?.windowId, 1)
        assertEquals(globalFocus.windowOrNil?.windowId, 1)
    }

    @Test func testFastBounceExpiredEntryIsNoop() async {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        let detected = TestWindow.new(id: 2, parent: Workspace.get(byName: "other").rootTilingContainer)
        config.onWindowDetected = [noFocusRule]
        await runOnWindowDetected(ifConventional: detected)

        TestApp.shared.focusedWindow = detected
        fastBounceNoFocusSuppression(windowId: 2, pid: nil, now: Date().addingTimeInterval(noFocusSuppressionTtl + 0.1))

        assertEquals((TestApp.shared.focusedWindow as? TestWindow)?.windowId, 2) // Expired: no bounce
    }

    @Test func testFastBounceUnknownWindowIsNoop() {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        let other = TestWindow.new(id: 3, parent: workspace.rootTilingContainer)

        TestApp.shared.focusedWindow = other // Focus change with no armed suppression
        fastBounceNoFocusSuppression(windowId: 3, pid: nil)

        assertEquals((TestApp.shared.focusedWindow as? TestWindow)?.windowId, 3) // Untouched
    }

    @Test func testPreArmMatchesAppIdOnlyRule() {
        let workspace = Workspace.get(byName: name)
        let focused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(focused.focusWindow(), true)
        config.onWindowDetected = [
            WindowDetectedCallback(
                matcher: .legacy(LegacyWindowDetectedCallbackMatcher(appId: "com.example.app")),
                noFocus: true,
                rawRun: .empty,
            ),
        ]

        // Window 42 not yet in the tree — pre-arm fires straight off the AX windowCreated event
        preArmNoFocusSuppression(windowId: 42, pid: 99, appBundleId: "com.example.app", appName: nil)

        assertEquals(noFocusSuppression[42]?.restoreWindowId, 1)
        assertEquals(noFocusSuppression[42]?.pid, 99)
    }

    @Test func testPreArmSkipsWindowConditionedRule() {
        let workspace = Workspace.get(byName: name)
        assertEquals(TestWindow.new(id: 1, parent: workspace.rootTilingContainer).focusWindow(), true)
        config.onWindowDetected = [
            WindowDetectedCallback(
                matcher: .legacy(LegacyWindowDetectedCallbackMatcher(
                    appId: "com.example.app",
                    windowTitleRegexSubstring: .new("Notification").getOrDie(),
                )),
                noFocus: true,
                rawRun: .empty,
            ),
        ]

        // Title can't be evaluated before the window is in the tree — must NOT pre-arm
        preArmNoFocusSuppression(windowId: 42, pid: 99, appBundleId: "com.example.app", appName: nil)

        assertEquals(noFocusSuppression.isEmpty, true)
    }

    @Test func testPreArmSkipsNonMatchingApp() {
        let workspace = Workspace.get(byName: name)
        assertEquals(TestWindow.new(id: 1, parent: workspace.rootTilingContainer).focusWindow(), true)
        config.onWindowDetected = [
            WindowDetectedCallback(
                matcher: .legacy(LegacyWindowDetectedCallbackMatcher(appId: "com.example.app")),
                noFocus: true,
                rawRun: .empty,
            ),
        ]

        preArmNoFocusSuppression(windowId: 42, pid: 99, appBundleId: "com.other.app", appName: nil)

        assertEquals(noFocusSuppression.isEmpty, true)
    }

    @Test func testPreArmSkipsCommandMatcherAndNonNoFocusRules() {
        let workspace = Workspace.get(byName: name)
        assertEquals(TestWindow.new(id: 1, parent: workspace.rootTilingContainer).focusWindow(), true)
        config.onWindowDetected = [
            WindowDetectedCallback(matcher: .command(.empty), noFocus: true, rawRun: .empty), // Command matcher: needs the window
            WindowDetectedCallback( // Matching app, but no-focus not set
                matcher: .legacy(LegacyWindowDetectedCallbackMatcher(appId: "com.example.app")),
                rawRun: .empty,
            ),
        ]

        preArmNoFocusSuppression(windowId: 42, pid: 99, appBundleId: "com.example.app", appName: nil)

        assertEquals(noFocusSuppression.isEmpty, true)
    }
}
