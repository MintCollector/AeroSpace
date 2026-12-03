import Common
import Foundation

@MainActor func normalizeLayoutReason() async throws {
    for workspace in Workspace.all {
        let windows: [Window] = workspace.allLeafWindowsRecursive
        try await _normalizeLayoutReason(workspace: workspace, windows: windows)
    }
    try await _normalizeLayoutReason(workspace: globalFocus.workspace, windows: macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self))
    try await validateStillPopups()
    try await validateProvisionalFloats()
}

/// How long a window floated on unanswered AX reads keeps getting re-classified.
let provisionalFloatRecheckWindow: TimeInterval = 15

@MainActor
private func validateProvisionalFloats() async throws {
    let now = Date()
    for window in MacWindow.allWindows {
        guard let deadline = window.provisionalFloatDeadline else { continue }
        guard window.parent is FloatingWindowsContainer, !window.isExplicitlyUnmanaged, let workspace = window.nodeWorkspace else {
            window.provisionalFloatDeadline = nil
            continue
        }
        let (type, isAxReady) = try await window.macApp.getAxUiElementWindowTypeAndReadiness(
            window.windowId, try await window.macApp.getWindowLevel(window.windowId, .cancellable), .cancellable)
        if !isAxReady {
            if now > deadline {
                window.provisionalFloatDeadline = nil
                focusLog("[validate-provisional] giving up: id=\(window.windowId) app=\(window.app.name ?? "?") AX still not ready")
            }
            continue
        }
        window.provisionalFloatDeadline = nil
        if type == .window {
            focusLog("[validate-provisional] reclassifying float → tiling: id=\(window.windowId) app=\(window.app.name ?? "?") ws '\(workspace.name)'")
            try await window.relayoutWindow(on: workspace, .cancellable, forceTile: true, autoTile: true)
        }
    }
}

@MainActor private func validateStillPopups() async throws {
    for node in macosPopupWindowsContainer.children {
        let popup = (node as! MacWindow)
        if popup.isExplicitlyUnmanaged { continue }
        let windowLevel = try await popup.getWindowLevel(.cancellable)
        if try await popup.isWindowHeuristic(windowLevel, .cancellable) {
            focusLog("[validate-popups] reclassifying popup → window: id=\(popup.windowId) app=\(popup.app.name ?? "?") bundle=\(popup.app.rawAppBundleId ?? "?") → ws '\(globalFocus.workspace.name)'")
            try await popup.relayoutWindow(on: globalFocus.workspace, .cancellable)
            await runOnWindowDetected(ifConventional: popup)
        }
    }
}

@MainActor private func _normalizeLayoutReason(workspace: Workspace, windows: [Window]) async throws {
    let cm = CancellationMode.cancellable
    let states = try await windows.mapConcurrentlyOnMain(cm) { try await $0.getMacosWindowNativeState(cm) }
    for (window, state) in zip(windows, states) {
        let isMacosFullscreen = state == .nativeFullscreen
        let isMacosMinimized = state == .nativeMinimized
        let isMacosWindowOfHiddenApp = !isMacosFullscreen && !isMacosMinimized &&
            !config.automaticallyUnhideMacosHiddenApps && window.macAppUnsafe.nsApp.isHidden
        switch window.layoutReason {
            case .standard:
                guard let parent = window.windowParentCases else { continue }
                switch true {
                    case isMacosFullscreen:
                        if window.isFloating { try await window.asMacWindow().saveFloatingPositionIfNeeded() }
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    case isMacosMinimized:
                        if window.isFloating { try await window.asMacWindow().saveFloatingPositionIfNeeded() }
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: macosMinimizedWindowsContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
                    case isMacosWindowOfHiddenApp:
                        if window.isFloating { try await window.asMacWindow().saveFloatingPositionIfNeeded() }
                        window.layoutReason = .macos(prevParentKind: parent.kind)
                        window.bind(to: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    default: break
                }
            case .macos(let prevParentKind):
                if !isMacosFullscreen && !isMacosMinimized && !isMacosWindowOfHiddenApp {
                    try await exitMacOsNativeUnconventionalState(window: window, prevParentKind: prevParentKind, workspace: workspace, .cancellable)
                }
        }
    }
}

@MainActor func exitMacOsNativeUnconventionalState(
    window: Window,
    prevParentKind: WindowParentCases.Kind,
    workspace: Workspace,
    _ cm: CancellationMode,
) async throws {
    window.layoutReason = .standard
    switch prevParentKind {
        case .floatingWindowsContainer:
            window.bindAsFloatingWindow(to: workspace)
        case .tilingContainer:
            try await window.relayoutWindow(on: workspace, cm, forceTile: true, autoTile: true)
        case .macosPopupWindowsContainer: // Since the window was minimized/fullscreened it was mistakenly detected as popup. Relayout the window
            try await window.relayoutWindow(on: workspace, cm)
        case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer: // wtf case, should never be possible. But If encounter it, let's just re-layout window
            try await window.relayoutWindow(on: workspace, cm)
    }
}
