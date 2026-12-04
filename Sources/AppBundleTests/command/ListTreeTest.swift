@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
final class ListTreeTest {
    @Test func testParseListTreeCommand() {
        testParseSingleCommandSucc("list-tree", ListTreeCmdArgs(rawArgs: []))
    }

    // Pins the exact JSON keys the helper's tree DTOs decode, so a FormatVar rename can't
    // silently break list-tree's output contract.
    @Test func testFieldVarKeysMatchHelperContract() {
        assertEquals(Set(ListTreeCommand.windowVars.map { $0.rawValue }), [
            "window-id", "window-id-native", "window-title", "window-is-fullscreen", "window-layout",
            "window-x", "window-y", "window-width", "window-height", "window-section",
            "app-name", "app-bundle-id", "app-pid", "app-exec-path", "app-bundle-path",
        ])
        assertEquals(Set(ListTreeCommand.workspaceVars.map { $0.rawValue }), [
            "workspace", "workspace-is-focused", "workspace-is-visible", "workspace-root-container-layout",
        ])
        assertEquals(Set(ListTreeCommand.monitorVars.map { $0.rawValue }), [
            "monitor-id", "monitor-appkit-nsscreen-screens-id",
            "monitor-name", "monitor-is-main", "monitor-width", "monitor-height",
        ])
    }

    @MainActor
    @Test func testListTreeOutputShapeAndCachedRect() async throws {
        setUpWorkspacesForTests()
        let w = TestWindow.new(id: 5, parent: globalFocus.workspace.rootTilingContainer,
                               rect: Rect(topLeftX: 1, topLeftY: 1, width: 1, height: 1))
        // Cached layout rect differs from the AX rect on purpose; list-tree must report the cached one.
        w.lastAppliedLayoutPhysicalRect = Rect(topLeftX: 100, topLeftY: 200, width: 300, height: 400)

        let result = await ListTreeCommand(args: ListTreeCmdArgs(rawArgs: [])).run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)

        // Root is now an object: { "focused-window-id": Int?, "monitors": [...] }.
        let root = try JSONSerialization.jsonObject(with: Data(result.stdout.joined().utf8)) as! [String: Any]
        let monitors = root["monitors"] as! [[String: Any]]
        // focused-window-id key is always present (Int when something is focused, else NSNull/null).
        assertTrue(root["focused-window-id"] != nil)
        assertTrue(root["focused-window-id"] is Int || root["focused-window-id"] is NSNull)
        // monitor-id must be a number, not a "NULL-MONITOR-ID" sentinel string (helper decodes Int).
        assertTrue((monitors[0]["monitor-id"] as? Int) != nil)

        let allWindows = monitors
            .flatMap { ($0["workspaces"] as! [[String: Any]]) }
            .flatMap { ($0["windows"] as! [[String: Any]]) }
        let win = allWindows.first { ($0["window-id"] as? Int) == 5 }!
        assertEquals(win["window-x"] as? Int, 100)      // cached layout rect, not the AX rect (1)
        assertEquals(win["window-width"] as? Int, 300)
        assertEquals(Set(win.keys), Set(ListTreeCommand.windowVars.map { $0.rawValue }
                + ListTreeCommand.layoutRectKeys + ListTreeCommand.tiledRectKeys))
    }

    @MainActor
    @Test func testLayoutRectForHiddenWorkspaceIsMonitorRelative() async throws {
        setUpWorkspacesForTests()
        let hidden = Workspace.get(byName: name)
        TestWindow.new(id: 11, parent: hidden.rootTilingContainer)
        TestWindow.new(id: 12, parent: hidden.rootTilingContainer)
        assertTrue(!hidden.isVisible)

        let result = await ListTreeCommand(args: ListTreeCmdArgs(rawArgs: [])).run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        let root = try JSONSerialization.jsonObject(with: Data(result.stdout.joined().utf8)) as! [String: Any]
        let windows = (root["monitors"] as! [[String: Any]])
            .flatMap { $0["workspaces"] as! [[String: Any]] }
            .flatMap { $0["windows"] as! [[String: Any]] }
        let w11 = windows.first { ($0["window-id"] as? Int) == 11 }!
        let w12 = windows.first { ($0["window-id"] as? Int) == 12 }!
        let preview = hidden.previewLayoutRects()
        let origin = hidden.workspaceMonitorInfo.rect.topLeftCorner
        assertEquals(w11["window-layout-x"] as? Int, Int(preview[11]!.topLeftX - origin.x))
        assertEquals(w11["window-layout-width"] as? Int, Int(preview[11]!.width))
        assertTrue((w12["window-layout-x"] as! Int) > (w11["window-layout-x"] as! Int))
        for key in ListTreeCommand.layoutRectKeys { assertTrue(w11[key] is Int) }
    }

    /// An accordion stacks its windows; window-tiled-* puts them side by side, as tiles would
    @MainActor
    @Test func testTiledRectsSpreadAccordionWindows() async throws {
        setUpWorkspacesForTests()
        let hidden = Workspace.get(byName: name)
        hidden.rootTilingContainer.layout = .accordion
        TestWindow.new(id: 11, parent: hidden.rootTilingContainer)
        TestWindow.new(id: 12, parent: hidden.rootTilingContainer)

        let result = await ListTreeCommand(args: ListTreeCmdArgs(rawArgs: [])).run(.defaultEnv, .emptyStdin)
        assertEquals(result.exitCode.rawValue, 0)
        let root = try JSONSerialization.jsonObject(with: Data(result.stdout.joined().utf8)) as! [String: Any]
        let windows = (root["monitors"] as! [[String: Any]])
            .flatMap { $0["workspaces"] as! [[String: Any]] }
            .flatMap { $0["windows"] as! [[String: Any]] }
        let w11 = windows.first { ($0["window-id"] as? Int) == 11 }!
        let w12 = windows.first { ($0["window-id"] as? Int) == 12 }!
        let tiled = hidden.previewLayoutRects(asTiles: true)
        let origin = hidden.workspaceMonitorInfo.rect.topLeftCorner
        assertEquals(w12["window-tiled-x"] as? Int, Int(tiled[12]!.topLeftX - origin.x))
        assertEquals(w12["window-tiled-width"] as? Int, Int(tiled[12]!.width))
        func right(_ w: [String: Any], _ prefix: String) -> Int { (w["\(prefix)-x"] as! Int) + (w["\(prefix)-width"] as! Int) }
        assertTrue((w12["window-layout-x"] as! Int) < right(w11, "window-layout")) // stacked
        assertTrue((w12["window-tiled-x"] as! Int) >= right(w11, "window-tiled")) // side by side
    }
}
