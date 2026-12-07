import AppKit
import Common

@MainActor private var workspaceNameToWorkspace: [String: Workspace] = [:]

final class Workspace: TreeNode, NonLeafTreeNodeObject, Hashable, Comparable {
    let name: String
    nonisolated private let nameLogicalSegments: StringLogicalSegments
    /// Active `workspace --view-toggle` merges hosted by this workspace (ephemeral, in-memory only)
    var viewToggledStates: [ViewToggleState] = []
    /// workspace-sections: the layout `layout --root` gave the sections, for the sections to come.
    /// nil: default-root-container-layout
    var newSectionLayout: Layout? = nil

    @MainActor private init(_ name: String) {
        self.name = name
        self.nameLogicalSegments = name.toLogicalSegments()
        let container = mainMonitorInfo.toMonitorOrRearrangeMonitors().getWorkspacesContainerOrCreate()
        super.init(parent: container, adaptiveWeight: 0, index: 0)
        check(forceAssignedMonitorInfo?.toMonitorOrRearrangeMonitors().getWorkspacesContainerOrCreate().bindWorkspace(self) != false)
    }

    @MainActor static var all: [Workspace] {
        workspaceNameToWorkspace.values.sorted()
    }

    @MainActor static func get(byName name: String) -> Workspace {
        if let existing = workspaceNameToWorkspace[name] {
            return existing
        } else {
            let workspace = Workspace(name)
            workspaceNameToWorkspace[name] = workspace
            return workspace
        }
    }

    nonisolated static func < (lhs: Workspace, rhs: Workspace) -> Bool {
        lhs.nameLogicalSegments < rhs.nameLogicalSegments
    }

    override func getWeight(_ targetOrientation: Orientation) -> CGFloat {
        workspaceMonitorInfo.visibleRectPaddedByOuterGaps(forWorkspace: name).getDimension(targetOrientation)
    }

    override func setWeight(_ targetOrientation: Orientation, _ newValue: CGFloat) {
        die("It's not possible to change weight of Workspace")
    }

    @MainActor
    var description: String {
        let description = [
            ("name", name),
            ("isVisible", String(isVisible)),
            ("isEffectivelyEmpty", String(isEffectivelyEmpty)),
            ("doKeepAlive", String(config.persistentWorkspaces.contains(name))),
        ].map { "\($0.0): \(String(describing: $0.1).singleQuoted)" }.joined(separator: ", ")
        return "Workspace(\(description))"
    }

    @MainActor static func forceAssignWorkspaces() {
        for wsName in config.workspaceToMonitorForceAssignment.keys {
            let ws = Workspace.get(byName: wsName)
            // Fork: this runs on every refresh, several times per command. Re-binding a workspace already on its
            // monitor costs a stacktrace (unbindIfBound), reorders the monitor's workspaces and makes it the most recent
            if let monitor = ws.forceAssignedMonitorInfo,
               ws.parent === monitor.toMonitorOrRearrangeMonitors().getWorkspacesContainerOrCreate() { continue }
            check(ws.forceAssignedMonitorInfo?.bindWorkspace(ws) != false)
        }
    }

    @MainActor static func garbageCollectUnusedWorkspaces() {
        for name in config.persistentWorkspaces {
            _ = get(byName: name) // Make sure that all persistent workspaces are "cached"
        }
        let focus = globalFocus
        let garbage = workspaceNameToWorkspace.values.filter { workspace in
            !config.persistentWorkspaces.contains(workspace.name) &&
                workspace.isEffectivelyEmpty &&
                !workspace.isVisible &&
                workspace.name != focus.workspace.name
        }
        for workspace in garbage {
            workspaceNameToWorkspace.removeValue(forKey: workspace.name)
            workspace.unbindFromParent()
        }
    }

    nonisolated static func == (lhs: Workspace, rhs: Workspace) -> Bool {
        check((lhs === rhs) == (lhs.name == rhs.name), "lhs: \(lhs) rhs: \(rhs)")
        return lhs === rhs
    }

    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(name) }
}

struct ViewToggleState {
    let donorWorkspaceName: String
    let movedNodes: [(node: TreeNode, originalBinding: BindingData)]
}
