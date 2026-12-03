import AppKit
import Common

// Each monitor's own previous workspaces, for workspace-back-and-forth (and workspace --auto-back-and-forth).
// The history changes only when the monitor shows another workspace: focusing a workspace on another
// monitor, or another monitor, doesn't count, so going back stays on the monitor.

/// Keyed by the monitor's top-left corner, like the visible workspaces in Workspace.swift.
/// The workspaces the monitor showed before its current one, most recent first
@MainActor var monitorWorkspaceHistory: [CGPoint: [String]] = [:]
@MainActor private var lastKnownVisibleWorkspaces: [CGPoint: String] = [:]

/// Called in every refresh session (checkOnFocusChangedCallbacks_nonCancellable), so a workspace shown only
/// in the middle of a command sequence doesn't count; and by workspace-back-and-forth before it goes back
@MainActor func trackVisibleWorkspaces() {
    var visible: [CGPoint: String] = [:]
    for monitor in globalUnsortedMonitorInfos {
        visible[monitor.rect.topLeftCorner] = monitor.visibleWorkspace.name
    }
    recordVisibleWorkspaces(visible)
}

/// `visible`: the workspace each monitor shows now
@MainActor func recordVisibleWorkspaces(_ visible: [CGPoint: String]) {
    var known: [CGPoint: String] = [:]
    for (point, name) in visible {
        let old = lastKnownVisibleWorkspaces[point]
        // Dot workspaces (.scratchpad, .slack) hold stashed windows. One shows only while you look
        // at its window (.scratchpad just for the moment aero-helper pulls a window out of it):
        // never a place to go back to, and the monitor still counts as showing the workspace before it
        if name.starts(with: ".") {
            known[point] = old
            continue
        }
        known[point] = name
        guard let old, old != name else { continue }
        monitorWorkspaceHistory[point] = [old] + (monitorWorkspaceHistory[point] ?? []).filter { $0 != old }
    }
    lastKnownVisibleWorkspaces = known
}

/// The workspaces on a screen at the last refresh session. Going to one of them (focusing another
/// monitor) isn't arriving at it: its floating windows aren't raised or focused
@MainActor var workspacesOnScreen: Set<String> { Set(lastKnownVisibleWorkspaces.values) }

@MainActor func resetMonitorWorkspaceHistory() {
    monitorWorkspaceHistory = [:]
    lastKnownVisibleWorkspaces = [:]
}

extension MonitorInfo {
    /// The last workspace this monitor showed that isn't on a screen now and may be shown here
    /// (workspace-to-monitor-force-assignment)
    @MainActor var backAndForthWorkspace: Workspace? {
        let point = rect.topLeftCorner
        return (monitorWorkspaceHistory[point] ?? []).lazy
            .map { Workspace.get(byName: $0) }
            .first { ws in !ws.isVisible && (ws.forceAssignedMonitorInfo.map { $0.rect.topLeftCorner == point } ?? true) }
    }
}
