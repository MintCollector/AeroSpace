import AppKit
import Common

@MainActor
private(set) var activeRefreshTask: Task<(), any Error>? = nil

@MainActor
func scheduleCancellableCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) {
    if screenSleepWakeInProgress { return }
    activeRefreshTask?.cancel()
    let prev = activeRefreshTask
    activeRefreshTask = Task.startUnstructured { @MainActor in
        _ = await prev?.result
        try checkCancellation(.cancellable)
        await runHeavyCompleteRefreshSession(
            event,
            assumeCancellable: true,
            optimisticallyPreLayoutWorkspaces: optimisticallyPreLayoutWorkspaces,
        )
    }
}

@MainActor
func cancelCancellableCompleteRefreshSession() {
    activeRefreshTask?.cancel()
    activeRefreshTask = nil
}

@MainActor
func runHeavyCompleteRefreshSession(
    _ event: RefreshSessionEvent,
    assumeCancellable: Bool,
    layoutWorkspaces shouldLayoutWorkspaces: Bool = true,
    optimisticallyPreLayoutWorkspaces: Bool = false,
) async {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    if !TrayMenuModel.shared.isEnabled {
        TabHeadersPanelController.shared.closeAll()
        return
    }
    if screenSleepWakeInProgress { return }
    let res = await Result {
        try await $refreshSessionEvent.withValue(event) {
            if case .current(let nativeFocused) = try await readNativeFocus(.cancellable) {
                if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
                updateFocusCache(nativeFocused)
            }

            if shouldLayoutWorkspaces && optimisticallyPreLayoutWorkspaces { try await layoutWorkspaces() }

            await refreshModel_nonCancellable()
            try await refresh()
            gcMonitors()

            updateTrayText()
            SecureInputPanel.shared.refresh()
            try await normalizeLayoutReason()
            // After detection and normalization: the check sees where this refresh left every window
            if await recheckWindowRules(MacWindow.allWindows) {
                await refreshModel_nonCancellable()
                updateTrayText()
            }
            if shouldLayoutWorkspaces { try await layoutWorkspaces() }
        }
    }
    switch res {
        case .success(()): break
        case .failure(let err as CancellationError): check(assumeCancellable, "Non cancellable refresh session was canceled: \(err) (\(type(of: err)))")
        case .failure(let err): die("Illegal error: \(err)")
    }
}

@MainActor
func runLightSession<T>(
    _ event: RefreshSessionEvent,
    _: RunSessionGuard,
    body: @MainActor () async throws -> T,
) async throws -> T {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    activeRefreshTask?.cancel() // Give priority to runSession
    return try await $refreshSessionEvent.withValue(event) {
        if case .current(let nativeFocused) = try await readNativeFocus(.cancellable) {
            if let nativeFocused { try await debugWindowsIfRecording(nativeFocused, .cancellable) }
            updateFocusCache(nativeFocused)
        }
        let focusBefore = globalFocus.windowOrNil

        await refreshModel_nonCancellable()
        let result = try await body()
        await refreshModel_nonCancellable()

        let focusAfter = globalFocus.windowOrNil

        updateTrayText()
        SecureInputPanel.shared.refresh()
        if !event.isFocusFollowsMouse { try await layoutWorkspaces() }
        if focusBefore != focusAfter {
            focusAfter?.nativeFocus() // syncFocusToMacOs
        }
        if !event.isFocusFollowsMouse { scheduleCancellableCompleteRefreshSession(event) }
        return result
    }
}

enum RunSessionGuard: Sendable {
    case forceRun

    @MainActor
    static var isServerEnabled: Self? { TrayMenuModel.shared.isEnabled ? forceRun : nil }
    @MainActor
    static func isServerEnabled(orIsEnableCommand command: (any Command)?) -> Self? {
        command is EnableCommand ? .forceRun : .isServerEnabled
    }
    @MainActor
    static func checkServerIsEnabledOrDie(fileId: MyFileId = #myFileId) -> Self {
        .isServerEnabled ?? dieT("server is disabled", fileId: fileId)
    }
}

@MainActor
func refreshModel_nonCancellable() async {
    if refreshSessionEvent?.isFocusFollowsMouse == true {
        await checkOnFocusChangedCallbacks_nonCancellable()
    } else {
        Workspace.garbageCollectUnusedWorkspaces()
        Workspace.forceAssignWorkspaces()
        await checkOnFocusChangedCallbacks_nonCancellable()
        normalizeContainers()
    }
}

@MainActor
private func refresh() async throws {
    // Garbage collect terminated apps and windows before working with all windows
    let mapping = try await MacApp
        .refreshAllAndGetAliveWindowIds(frontmostAppBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    let aliveWindowIds = mapping.values.flatMap(\.keys).toSet()

    for window in MacWindow.allWindows {
        if !aliveWindowIds.contains(window.windowId) {
            window.lifeStatus = .dead
            window.garbageCollect(skipClosedWindowsCache: false)
        }
    }
    // Register windows in spatial (left→right, top→bottom) order so the fallback placement path
    // (windows with no closed-windows-cache record) lands deterministically instead of in Swift
    // dictionary key order. The cache-restore path overrides this when it has a record. The sort is
    // global across all apps because a workspace's windows interleave by screen position, not by app.
    let toRegister = mapping.flatMap { app, windows in
        windows.map { (app: app, windowId: $0.key, lifeStatus: $0.value) }
    }
    // Only new windows need the order. Most refreshes have none: skip the WindowServer round trip then
    let hasNewWindows = toRegister.contains { MacWindow.allWindowsMap[$0.windowId] == nil }
    let cgSnapshot = hasNewWindows ? readCgWindowSnapshot() : [:]
    let rectOf: (_ entry: (app: MacApp, windowId: OpaqueWindowId, lifeStatus: WindowLifeStatus)) -> Rect? = { entry in
        entry.app.nativeWindowId(of: entry.windowId).flatMap { cgSnapshot[$0]?.rect }
    }
    for entry in sortedForRegistration(toRegister, rectOf: rectOf) {
        try await MacWindow.getOrRegister(windowId: entry.windowId, macApp: entry.app).lifeStatus = entry.lifeStatus
    }

    // Garbage collect workspaces after apps, because workspaces contain apps.
    Workspace.garbageCollectUnusedWorkspaces()
}

func refreshObs(_: AXObserver, _ element: AXUIElement, notif: CFString, _: UnsafeMutableRawPointer?) {
    let notif = notif as String
    // Resolve the event's windowId here on the app's AX thread — the element in the notification
    // IS the window, so no extra cross-process AX query is needed later. Feeds the no-focus
    // pre-arm/fast-bounce, which must not wait for the refresh session (its getNativeFocusedWindow
    // round-trip can take hundreds of ms against a busy app).
    let isWindowCreated = notif == kAXWindowCreatedNotification
    let isFocusChange = notif == kAXFocusedWindowChangedNotification
    let eventWindowId: UInt32? = (isWindowCreated || isFocusChange) ? element.containingNativeWindowId() : nil
    var elementPid: pid_t = 0
    // Not `isWindowCreated && unsafe ...`: `unsafe` may not appear to the right of a
    // non-assignment operator. The `if` keeps the AX call short-circuited all the same.
    var havePid = false
    if eventWindowId != nil {
        havePid = unsafe AXUIElementGetPid(element, &elementPid) == .success
    }
    Task.startUnstructured { @MainActor in
        if !TrayMenuModel.shared.isEnabled { return }
        // AX notifications come from the subscriptions of a registered app, so its MacApp is there
        if let eventWindowId, havePid, let macApp = MacApp.allAppsMap[elementPid] {
            if isWindowCreated {
                // Shield the window against focus stealing before the (slow) tree registration.
                let windowId = macApp.getOrRegisterOpaqueWindowId(eventWindowId)
                let app = macApp.nsApp
                _ = preArmWindowExpectations(windowId: windowId, pid: elementPid, appBundleId: app.bundleIdentifier, appName: app.localizedName)
                preArmNoFocusSuppression(windowId: windowId, pid: elementPid, appBundleId: app.bundleIdentifier, appName: app.localizedName)
            } else if isFocusChange, let windowId = macApp.opaqueWindowId(of: eventWindowId) {
                fastBounceNoFocusSuppression(windowId: windowId, pid: nil)
            }
        }
        scheduleCancellableCompleteRefreshSession(.ax(notif))
    }
}

enum OptimalHideCorner {
    case bottomLeftCorner, bottomRightCorner
}

@MainActor
private func layoutWorkspaces() async throws {
    if screenSleepWakeInProgress { return }
    if !TrayMenuModel.shared.isEnabled {
        TabHeadersPanelController.shared.closeAll()
        for workspace in Workspace.all {
            workspace.allLeafWindowsRecursive.forEach { $0.unhideFromCorner() }
            _ = try await workspace.layoutWorkspace() // Unhide tiling windows from corner
        }
        FocusedWindowBorderPanel.shared.hide()
        return
    }
    let monitors = globalUnsortedMonitorInfos
    var tabHeaderSnapshots: [TabHeaderSnapshot] = []
    // to reduce flicker, first unhide visible workspaces, then hide invisible ones
    for monitor in monitors {
        let workspace = monitor.visibleWorkspace
        tabHeaderSnapshots += try await workspace.layoutWorkspace()
        // On workspace switch, raise floating windows above the tiled windows so they're visible on
        // arrival. Sorted ascending by lastFocusedAt so the most-recently-used float ends up topmost.
        // The focused window is raised on top of these afterwards by the caller (syncFocusToMacOs).
        if workspacesNeedingFloatingRaise.remove(workspace.name) != nil {
            for window in workspace.floatingWindows.sorted(by: { $0.lastFocusedAt < $1.lastFocusedAt }) {
                window.nativeRaise()
            }
        }
    }
    // unhide sticky windows from non-visible workspaces
    for workspace in Workspace.all where !workspace.isVisible {
        for window in workspace.allLeafWindowsRecursive {
            let macWindow = window as! MacWindow
            if macWindow.isSticky { macWindow.unhideFromCorner() }
        }
    }
    try await hideNonStickyWindows(of: Workspace.all.filter { !$0.isVisible }, monitors: monitors)
    TabHeadersPanelController.shared.refresh(with: tabHeaderSnapshots)

    await refreshFocusedWindowBorder()
    await flushPendingCallbackMoveMouse() // A focus callback's move-mouse that waited for this layout
}

/// Hides the windows of invisible workspaces, sticky ones excepted
@MainActor
func hideNonStickyWindows(of workspaces: [Workspace], monitors: [MonitorInfo]) async throws {
    for workspace in workspaces {
        // A refresh can garbage-collect an empty workspace while an earlier iteration awaits. It is then unbound from
        // the tree: no monitor, no windows to hide
        guard let monitor = workspace.nodeMonitorInfo else { continue }
        let corner = monitor.optimalHideCorner(monitors: monitors)
        for window in workspace.allLeafWindowsRecursive {
            if (window as? MacWindow)?.isSticky == true { continue }
            try await window.hideInCorner(corner)
        }
    }
}

@MainActor
private func normalizeContainers() {
    // Can't do it only for visible workspace because most of the commands support --window-id and --workspace flags
    for workspace in Workspace.all {
        workspace.normalizeContainers()
    }
}
