@testable import AppBundle
import Common
import Foundation
import Testing

// on-focus-changed runs before layout. A new tiled window still sits where its app drew it (Ardia opens one
// right on top of the window it came from), so `move-mouse window-lazy-center` saw the mouse "inside" it and
// stayed put, and then layout moved the window away. The move now waits for the window's first layout.
@MainActor
@Suite(.serializedGlobally)
final class MouseFollowAfterLayoutTest {
    init() { setUpWorkspacesForTests() }
    isolated deinit {
        isRunningFocusCallbacks = false
        pendingCallbackMoveMouse = nil
    }

    private let drawnRect = Rect(topLeftX: 100, topLeftY: 40, width: 2500, height: 1400)
    private let tiledRect = Rect(topLeftX: 1760, topLeftY: 35, width: 1670, height: 1400)

    @Test func testCallbackMoveMouseWaitsForANewTiledWindow() async {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).rootTilingContainer, rect: drawnRect)
        assertTrue(window.focusWindow())
        let before = mouseLocation

        isRunningFocusCallbacks = true
        let result = await parseCommand("move-mouse window-lazy-center").cmdOrDie.run(.defaultEnv, .emptyStdin)

        assertEquals(result.exitCode.rawValue, 0)
        assertEquals(mouseLocation, before)
        assertEquals(pendingCallbackMoveMouse?.windowId, window.windowId)
        assertEquals(pendingCallbackMoveMouse?.lazy, true)
    }

    @Test func testCallbackMoveMouseDoesNotWaitForALaidOutWindow() async {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).rootTilingContainer, rect: drawnRect)
        window.lastAppliedLayoutPhysicalRect = tiledRect
        assertTrue(window.focusWindow())

        isRunningFocusCallbacks = true
        _ = await parseCommand("move-mouse window-lazy-center --fail-if-noop").cmdOrDie.run(.defaultEnv, .emptyStdin)

        assertEquals(pendingCallbackMoveMouse, nil)
    }

    @Test func testKeyBindingMoveMouseDoesNotWait() async {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).rootTilingContainer, rect: drawnRect)
        assertTrue(window.focusWindow())

        isRunningFocusCallbacks = false
        _ = await parseCommand("move-mouse window-lazy-center --fail-if-noop").cmdOrDie.run(.defaultEnv, .emptyStdin)

        assertEquals(pendingCallbackMoveMouse, nil)
    }

    @Test func testFloatingWindowDoesNotWait() async {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).floatingWindowsContainer, rect: drawnRect)
        assertTrue(window.focusWindow())

        isRunningFocusCallbacks = true
        _ = await parseCommand("move-mouse window-lazy-center --fail-if-noop").cmdOrDie.run(.defaultEnv, .emptyStdin)

        assertEquals(pendingCallbackMoveMouse, nil)
    }

    @Test func testAfterLayoutAimsAtTheTiledRect() async {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).rootTilingContainer, rect: drawnRect)
        assertTrue(window.focusWindow())
        let now = Date()
        pendingCallbackMoveMouse = PendingCallbackMoveMouse(windowId: window.windowId, lazy: true, since: now)
        window.lastAppliedLayoutPhysicalRect = tiledRect

        // The mouse is over where the app drew the window, outside where tiling put it
        let target = await resolvePendingCallbackMoveMouse(mouse: Point(x: 500, y: 500), now: now)

        assertEquals(target, tiledRect.center)
        assertEquals(pendingCallbackMoveMouse, nil)
    }

    @Test func testAfterLayoutLazyStaysWhenTheMouseIsAlreadyThere() async {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).rootTilingContainer, rect: drawnRect)
        assertTrue(window.focusWindow())
        let now = Date()
        pendingCallbackMoveMouse = PendingCallbackMoveMouse(windowId: window.windowId, lazy: true, since: now)
        window.lastAppliedLayoutPhysicalRect = tiledRect

        assertEquals(await resolvePendingCallbackMoveMouse(mouse: Point(x: 2000, y: 500), now: now), nil)
        assertEquals(pendingCallbackMoveMouse, nil)
    }

    @Test func testStillWaitingBeforeLayout() async {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).rootTilingContainer, rect: drawnRect)
        assertTrue(window.focusWindow())
        let now = Date()
        let pending = PendingCallbackMoveMouse(windowId: window.windowId, lazy: true, since: now)
        pendingCallbackMoveMouse = pending

        assertEquals(await resolvePendingCallbackMoveMouse(mouse: Point(x: 500, y: 500), now: now), nil)
        assertEquals(pendingCallbackMoveMouse, pending)
    }

    @Test func testDroppedWhenFocusMovedOn() async {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer, rect: drawnRect)
        let other = TestWindow.new(id: 2, parent: workspace.rootTilingContainer, rect: drawnRect)
        assertTrue(other.focusWindow())
        let now = Date()
        pendingCallbackMoveMouse = PendingCallbackMoveMouse(windowId: window.windowId, lazy: false, since: now)
        window.lastAppliedLayoutPhysicalRect = tiledRect

        assertEquals(await resolvePendingCallbackMoveMouse(mouse: Point(x: 500, y: 500), now: now), nil)
        assertEquals(pendingCallbackMoveMouse, nil)
    }

    @Test func testDroppedWhenTooOld() async {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).rootTilingContainer, rect: drawnRect)
        assertTrue(window.focusWindow())
        let since = Date()
        pendingCallbackMoveMouse = PendingCallbackMoveMouse(windowId: window.windowId, lazy: false, since: since)
        window.lastAppliedLayoutPhysicalRect = tiledRect

        let later = since.addingTimeInterval(pendingCallbackMoveMouseTtl + 0.1)
        assertEquals(await resolvePendingCallbackMoveMouse(mouse: Point(x: 500, y: 500), now: later), nil)
        assertEquals(pendingCallbackMoveMouse, nil)
    }
}
