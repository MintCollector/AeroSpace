@testable import AppBundle
import Combine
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

    // forceAssignWorkspaces runs on every refresh, several times per command. Re-binding a workspace that is already
    // on its monitor is pure cost, and it reorders the monitor's workspaces
    @Test func testForceAssignLeavesAWorkspaceAlreadyOnItsMonitorAlone() {
        config.workspaceToMonitorForceAssignment = ["a": [.main]]
        Workspace.forceAssignWorkspaces()
        let other = Workspace.get(byName: "b")
        #expect(other.focusWorkspace())
        let container = mainMonitorInfo.toMonitorOrRearrangeMonitors().getWorkspacesContainerOrCreate()
        #expect(container.mostRecentChild === other)
        let order = container.children.map { ($0 as? Workspace)?.name }

        Workspace.forceAssignWorkspaces()

        #expect(container.mostRecentChild === other)
        assertEquals(container.children.map { ($0 as? Workspace)?.name }, order)
    }

    @Test func testForceAssignStillMovesAWorkspaceToItsMonitor() {
        let workspace = Workspace.get(byName: "a")
        #expect(workspace.focusWorkspace())
        config.workspaceToMonitorForceAssignment = ["a": [.main]]
        workspace.unbindFromParent()
        #expect(workspace.parent == nil)
        Workspace.forceAssignWorkspaces()
        #expect(workspace.nodeMonitorInfo?.rect.topLeftCorner == mainMonitorInfo.rect.topLeftCorner)
    }

    @Test func testUpdateTrayTextAfterGarbageCollection() {
        _ = Workspace.get(byName: "a")
        Workspace.garbageCollectUnusedWorkspaces()
        #expect(Workspace.get(byName: "a").focusWorkspace())
        updateTrayText()
        #expect(mainMonitorInfo.visibleWorkspace === globalFocus.workspace)
    }

    // updateTrayText runs on every refresh session. Each @Published notification re-renders the menu bar (upstream #2411)
    @Test func testUpdateTrayTextDoesNotPublishUnchangedValues() {
        #expect(Workspace.get(byName: "a").focusWorkspace())
        updateTrayText()
        var notifications = 0
        let subscription = TrayMenuModel.shared.objectWillChange.sink { notifications += 1 }
        defer { subscription.cancel() }

        updateTrayText()
        #expect(notifications == 0)

        #expect(Workspace.get(byName: "b").focusWorkspace())
        notifications = 0
        updateTrayText()
        #expect(notifications > 0)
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
