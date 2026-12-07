import AppKit
import Common

// `on-focus-changed` runs before layout. A new tiled window still sits where its app drew it (a browser opens
// one right on top of the window it came from), not where tiling will put it. `move-mouse window-*-center`
// from a focus callback, aimed at such a window, would check the wrong rect and then layout moves the
// window away from the mouse. So that move waits here and runs right after the next layout pass
// (`layoutWorkspaces`). Key bindings and the CLI still move the mouse at once.

struct PendingCallbackMoveMouse: Equatable {
    let windowId: OpaqueWindowId
    let lazy: Bool
    let since: Date
}

/// A pending move that layout hasn't released by then is dropped
let pendingCallbackMoveMouseTtl: TimeInterval = 1.0

/// True while `on-focus-changed` / `on-focused-monitor-changed` run
@MainActor var isRunningFocusCallbacks = false
@MainActor var pendingCallbackMoveMouse: PendingCallbackMoveMouse? = nil

extension Window {
    /// A tiled window that layout hasn't placed yet: its rect is still where the app drew it
    @MainActor var isAwaitingFirstTilingLayout: Bool {
        if isAwaitingOnWindowDetected { return true }
        return parent is TilingContainer && lastAppliedLayoutPhysicalRect == nil && !isHiddenInCorner && !isFullscreen
    }
}

/// Where the pending move should go now that layout ran, or nil to leave the mouse.
/// Keeps the pending move while its window still waits for layout; drops it once used, stale or moot.
@MainActor
func resolvePendingCallbackMoveMouse(mouse: Point, now: Date = Date()) async -> Point? {
    guard let pending = pendingCallbackMoveMouse else { return nil }
    guard now.timeIntervalSince(pending.since) < pendingCallbackMoveMouseTtl,
          let window = Window.get(byId: pending.windowId),
          window == globalFocus.windowOrNil
    else {
        pendingCallbackMoveMouse = nil
        return nil
    }
    if window.isAwaitingFirstTilingLayout { return nil }
    pendingCallbackMoveMouse = nil
    guard let rect = await window.mouseTargetRect() else { return nil }
    if pending.lazy && rect.contains(mouse) { return nil }
    return rect.center
}

@MainActor
func flushPendingCallbackMoveMouse() async {
    if let point = await resolvePendingCallbackMoveMouse(mouse: mouseLocation) {
        postMouseMove(point)
    }
}
