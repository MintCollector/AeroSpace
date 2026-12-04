@testable import AppBundle
import Testing

@MainActor
@Suite(.serializedGlobally)
struct WorkspaceTest {
    init() { setUpWorkspacesForTests() }

    @Test func testGarbageCollectedWorkspaceIsUnbound() {
        let garbage = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        #expect(garbage.parent == nil)
        #expect(Workspace.get(byName: "a") !== garbage)
    }

    @Test func testGarbageCollectAndForceAssignDontDuplicateWorkspaces() {
        config.workspaceToMonitorForceAssignment = ["a": [.main]]
        for _ in 1 ... 3 {
            Workspace.garbageCollectUnusedWorkspaces()
            Workspace.forceAssignWorkspaces()
        }
        let container = mainMonitorInfo.toMonitorOrRearrangeMonitors().getWorkspacesContainerOrCreate()
        assertEquals(container.children.filterIsInstance(of: Workspace.self).count { $0.name == "a" }, 1)
    }

    @Test func testUpdateTrayTextAfterGarbageCollection() {
        _ = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        #expect(Workspace.get(byName: "a").focusWorkspace())
        updateTrayText()
        #expect(mainMonitorInfo.visibleWorkspace === globalFocus.workspace)
    }

    @Test func testHidingWindowsSkipsAWorkspaceGarbageCollectedMidLayout() async throws {
        // layoutWorkspaces takes Workspace.all, then awaits while it hides windows. A refresh may garbage-collect one
        // of the workspaces meanwhile: hiding its windows must not ask for its monitor
        let garbage = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        try await hideNonStickyWindows(of: [garbage], monitors: globalUnsortedMonitorInfos)
    }

    @Test func testGarbageCollectedWorkspaceFallsBackToTheMainMonitor() {
        // Code that held the workspace across an await may still ask for its monitor
        let garbage = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        assertEquals(garbage.workspaceMonitorInfo.rect.topLeftCorner, mainMonitorInfo.rect.topLeftCorner)
    }
}
