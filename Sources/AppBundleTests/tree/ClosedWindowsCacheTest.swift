@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
final class ClosedWindowsCacheTest {
    init() {
        setUpWorkspacesForTests()
        resetClosedWindowsCache()
        testScreenIsLocked = false
    }

    isolated deinit { testScreenIsLocked = false }

    /// macOS reused the id of a window that really closed: the new window is new, not one to restore (#2234)
    @Test func testReusedIdOfAReallyClosedWindowIsNotRestored() async throws {
        let workspace = Workspace.get(byName: name)
        let closed = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        cacheClosedWindowIfNeeded()
        markWindowAsReallyClosedIfScreenIsUnlocked(closed.windowId)
        closed.unbindFromParent()

        let reused = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        assertEquals(try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: reused), false)
    }

    /// The screen locked: windows only look closed, and come back from the cache once it unlocks
    @Test func testWindowThatClosedWhileLockedIsRestored() async throws {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        cacheClosedWindowIfNeeded()
        testScreenIsLocked = true
        markWindowAsReallyClosedIfScreenIsUnlocked(window.windowId)
        testScreenIsLocked = false

        assertEquals(try await restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window), true)
    }

    @Test func testRestoreSkipsMissingWindowsAndPreservesOrder() {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        let w1 = TestWindow.new(id: 1, parent: root)
        TestWindow.new(id: 2, parent: root) // w2 — will be "not yet alive" on restore
        let w3 = TestWindow.new(id: 3, parent: root)
        let frozen = FrozenContainer(root)

        // Rebuild from frozen with window 2 missing (staggered reappearance).
        root.unbindFromParent()
        let alive: [OpaqueWindowId: Window] = [1: w1, 3: w3]
        restoreTreeRecursive(frozenContainer: frozen, parent: workspace, index: INDEX_BIND_LAST, lookup: { alive[$0] })

        let order = workspace.rootTilingContainer.children.compactMap { ($0 as? TestWindow)?.windowId }
        assertEquals(order, [1, 3]) // w2 skipped, w1/w3 keep relative order, no crash
    }
}
