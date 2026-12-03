@testable import AppBundle
import Common
import XCTest

@MainActor
final class WorkspaceTest: XCTestCase {
    override func setUp() async throws { setUpWorkspacesForTests() }

    func testGarbageCollectedWorkspaceIsUnbound() {
        let garbage = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        XCTAssertNil(garbage.parent)
        XCTAssertTrue(Workspace.get(byName: "a") !== garbage)
    }

    func testGarbageCollectAndForceAssignDontDuplicateWorkspaces() {
        config.workspaceToMonitorForceAssignment = ["a": [.main]]
        for _ in 1 ... 3 {
            Workspace.garbageCollectUnusedWorkspaces()
            Workspace.forceAssignWorkspaces()
        }
        let container = mainMonitorInfo.toMonitorOrRearrangeMonitors().getWorkspacesContainerOrCreate()
        assertEquals(container.children.filterIsInstance(of: Workspace.self).count { $0.name == "a" }, 1)
    }

    func testUpdateTrayTextAfterGarbageCollection() {
        _ = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        XCTAssertTrue(Workspace.get(byName: "a").focusWorkspace())
        updateTrayText()
        XCTAssertTrue(mainMonitorInfo.visibleWorkspace === globalFocus.workspace)
    }

    func testHidingWindowsSkipsAWorkspaceGarbageCollectedMidLayout() async throws {
        // layoutWorkspaces takes Workspace.all, then awaits while it hides windows. A refresh may garbage-collect one
        // of the workspaces meanwhile: hiding its windows must not ask for its monitor
        let garbage = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        try await hideNonStickyWindows(of: [garbage], monitors: globalUnsortedMonitorInfos)
    }

    func testGarbageCollectedWorkspaceFallsBackToTheMainMonitor() {
        // Code that held the workspace across an await may still ask for its monitor
        let garbage = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        assertEquals(garbage.workspaceMonitorInfo.rect.topLeftCorner, mainMonitorInfo.rect.topLeftCorner)
    }
}
