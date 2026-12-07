import AppKit
import Common

// Potential alternative implementation
// https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md
// (only available since #macos14)
final class MacApp: AbstractApp {
    /*conforms*/ let pid: Int32
    /*conforms*/ let rawAppBundleId: String?
    let appId: KnownBundleId?
    let nsApp: NSRunningApplication
    private let axApp: ThreadGuardedValue<AXUIElement>
    private let appAxSubscriptions: ThreadGuardedValue<[AxSubscription]> // keep subscriptions in memory
    private let windows: ThreadGuardedValue<[UInt32: AxWindow]> = .init([:])
    private var windowsCount = 0
    private var thread: Thread?
    private var setFrameJobs: [OpaqueWindowId: RunLoopJob] = [:]
    // Never pruned: while the screen is locked, AX reports windows as gone, and closedWindowsCache matches
    // the windows re-detected after unlock by their OpaqueWindowId
    // todo: start prunning after we get rid of closedWindowsCache
    private var windowIdMapping = BiDictionary<OpaqueWindowId, UInt32>()
    @MainActor private static var focusJob: RunLoopJob? = nil
    @MainActor private static var focusVerification: Task<Void, Never>? = nil

    /*conforms*/ var name: String? { nsApp.localizedName }
    /*conforms*/ var execPath: String? { nsApp.executableURL?.path }
    /*conforms*/ var bundlePath: String? { nsApp.bundleURL?.path }

    // todo think if it's possible to integrate this global mutable state to https://github.com/nikitabobko/AeroSpace/issues/1215
    //      and make deinitialization automatic in deinit
    @MainActor static var allAppsMap: [pid_t: MacApp] = [:]
    @MainActor private static var wipPids: [pid_t: AwaitableOneTimeBroadcastLatch] = [:]
    @MainActor static var failedRegistrationRetryAfter: [pid_t: Date] = [:]
    @MainActor private static var failedRegistrationFailures: [pid_t: Int] = [:]
    // Exponential backoff for failed AX registrations. The FIRST retry is fast: a just-launched app
    // whose AX API isn't subscribable for the first few ms must still get tiled promptly — a flat
    // multi-second delay made every new app appear to "hang" before tiling. Repeated failures (a
    // genuinely unsubscribable app) back off, doubling up to the cap, so we never retry in a tight
    // CPU-spiking loop — the property #2085 originally protected.
    static let failedRegistrationRetryDelay: TimeInterval = 0.1 // base / first-failure delay
    static let failedRegistrationMaxRetryDelay: TimeInterval = 5

    /// Decides whether a failed-registration retry for `pid` should be throttled (skipped).
    /// If a throttle deadline is set and still in the future, returns `true` (skip).
    /// If the deadline has passed, it is cleared and `false` is returned (proceed).
    /// The failure count is intentionally retained on expiry so a subsequent failure keeps backing
    /// off; it is reset only on success/destroy via `clearFailedRegistration`.
    /// `now` is injectable to keep this pure and testable.
    @MainActor static func shouldThrottleFailedRegistration(_ pid: pid_t, now: Date = Date()) -> Bool {
        if let retryAfter = failedRegistrationRetryAfter[pid] {
            if retryAfter > now { return true }
            failedRegistrationRetryAfter[pid] = nil
        }
        return false
    }

    /// Records a failed registration for `pid`, throttling retries with exponential backoff:
    /// `base * 2^priorFailures`, capped at `failedRegistrationMaxRetryDelay`.
    /// Returns the failure count (including this one) and the backoff delay applied.
    @MainActor @discardableResult
    static func recordFailedRegistration(_ pid: pid_t, now: Date = Date()) -> (failures: Int, delay: TimeInterval) {
        let priorFailures = failedRegistrationFailures[pid] ?? 0
        let delay = min(failedRegistrationMaxRetryDelay, failedRegistrationRetryDelay * pow(2, Double(priorFailures)))
        failedRegistrationFailures[pid] = priorFailures + 1
        failedRegistrationRetryAfter[pid] = now.addingTimeInterval(delay)
        return (priorFailures + 1, delay)
    }

    /// Clears any throttle state for `pid` (called on successful registration and on destroy).
    @MainActor static func clearFailedRegistration(_ pid: pid_t) {
        failedRegistrationRetryAfter[pid] = nil
        failedRegistrationFailures[pid] = nil
    }

    private init(
        _ nsApp: NSRunningApplication,
        _ axApp: AXUIElement,
        _ axSubscriptions: [AxSubscription],
        _ thread: Thread,
    ) {
        self.nsApp = nsApp
        self.axApp = .init(axApp)
        self.pid = nsApp.resolvedProcessIdentifier
        self.rawAppBundleId = nsApp.bundleIdentifier
        self.appId = nsApp.bundleIdentifier.flatMap { KnownBundleId.init(rawValue: $0) }
        assert(!axSubscriptions.isEmpty)
        self.appAxSubscriptions = .init(axSubscriptions)
        self.thread = thread
    }

    @MainActor @discardableResult static func getOrRegister(_ nsApp: NSRunningApplication) async throws -> MacApp? {
        // Don't perceive any of the lock screen windows as real windows
        // Otherwise, false positive ax notifications might trigger that lead to gcWindows
        if nsApp.bundleIdentifier == lockScreenAppBundleId { return nil }
        let pid = nsApp.resolvedProcessIdentifier
        // AX requests crash if you send them to yourself
        if pid == myPid { return nil }

        if let existing = allAppsMap[pid] { return existing }
        if shouldThrottleFailedRegistration(pid) { return nil }
        try checkCancellation(.cancellable)
        if let wip = wipPids[pid] {
            try await wip.await(.cancellable)
            return allAppsMap[pid]
        }
        let wip = AwaitableOneTimeBroadcastLatch()
        wipPids[pid] = wip

        let thread = Thread {
            $axTaskLocalAppThreadToken.withValue(AxAppThreadToken(pid: pid, idForDebug: nsApp.idForDebug)) {
                let axApp = AXUIElementCreateApplication(pid)
                // Bound every AX message to this app at 1s. The read path no longer uses AX
                // (list-tree reads CGWindowList), but mutations (setAxFrame etc.) still do —
                // a hung app then fails fast (~1s) instead of blocking the thread ~6s.
                AXUIElementSetMessagingTimeout(axApp, 1.0)
                let handlers: HandlerToNotifKeyMapping = unsafe [
                    (refreshObs, [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification]),
                ]
                let job = RunLoopJob(.cancellable)
                let subscriptions = (try? unsafe AxSubscription.bulkSubscribe(pid, axApp, job, handlers)) ?? []
                let isGood = !subscriptions.isEmpty
                let app = isGood ? MacApp(nsApp, axApp, subscriptions, Thread.current) : nil

                let appAxSubscriptionsThreadGuarded = app?.appAxSubscriptions
                let windowsThreadGuarded = app?.windows
                let axAppThreadGuarded = app?.axApp
                let idForDebug = nsApp.idForDebug

                Task.startUnstructured { @MainActor in
                    allAppsMap[pid] = app
                    if app != nil {
                        clearFailedRegistration(pid)
                    } else {
                        let (failures, delay) = recordFailedRegistration(pid)
                        focusLog("[app-register] \(idForDebug): AX subscribe failed (failure #\(failures)) — retry allowed after \(Int(delay * 1000))ms")
                    }
                    wipPids[pid] = nil
                    await wip.signalToAll()
                }
                if isGood {
                    CFRunLoopRun()

                    // Destroy AX objects in reverse order of their creation, and only after
                    // CFRunLoopRun returns, so no queued job can touch a destroyed value.
                    appAxSubscriptionsThreadGuarded?.destroy()
                    windowsThreadGuarded?.destroy()
                    axAppThreadGuarded?.destroy()
                }
            }
        }
        thread.name = "AxAppThread \(nsApp.idForDebug)"
        thread.start()

        try await wip.await(.cancellable)
        return allAppsMap[pid]
    }

    func nativeWindowId(of windowId: OpaqueWindowId) -> UInt32? { windowIdMapping.forward[windowId] }

    func opaqueWindowId(of nativeWindowId: UInt32) -> OpaqueWindowId? { windowIdMapping.backward[nativeWindowId] }

    /// Also called straight from AX notifications, before the refresh registers the window: the refresh then finds
    /// the same id
    @MainActor func getOrRegisterOpaqueWindowId(_ nativeWindowId: UInt32) -> OpaqueWindowId {
        if let existing = windowIdMapping.backward[nativeWindowId] { return existing }
        let windowId = OpaqueWindowId.nextUniqId()
        windowIdMapping.put(windowId, nativeWindowId)
        return windowId
    }

    func closeAndUnregisterAxWindow(_ windowId: OpaqueWindowId) {
        if serverArgs.isReadOnly { return }
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        guard let nativeWindowId = windowIdMapping.forward[windowId] else { return }
        _ = withWindowAsync(windowId, .cancellable) { [windows] window, job in
            guard let closeButton = window.getIndividual(Ax.closeButtonAttr) else { return }
            if AXUIElementPerformAction(closeButton.cast, kAXPressAction as CFString) == .success {
                guard windows.threadGuardedOrNil != nil else { return }
                windows.threadGuarded.removeValue(forKey: nativeWindowId)
            }
        }
    }

    func getAxSize(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> CGSize? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.sizeAttr)
        }
    }

    // todo merge together with detectNewWindows
    func getFocusedWindow(_ cm: CancellationMode) async throws -> Window? {
        let nativeWindowId = try await thread?.runInLoop(cm) { [nsApp, axApp, windows] (job) -> UInt32? in
            guard let axApp = axApp.threadGuardedOrNil else { return nil }
            guard windows.threadGuardedOrNil != nil else { return nil }
            return try axApp.getIndividual(Ax.focusedWindowAttr)
                .flatMap { try windows.threadGuarded.getOrRegisterAxWindow(windowId: $0.windowId, $0.ax.cast, nsApp, job) }?
                .windowId
        }
        guard let nativeWindowId else { return nil }
        return try await MacWindow.getOrRegister(windowId: getOrRegisterOpaqueWindowId(nativeWindowId), macApp: self)
    }

    @MainActor func nativeFocus(_ windowId: OpaqueWindowId) {
        nativeFocus(windowId, allowRetry: true)
    }

    /// Focusing a window of an app that isn't frontmost is a race: the AX raise says which window
    /// should be main, and activating the app makes macOS restore whichever window *it* still holds
    /// as main. When macOS wins, focus lands on a sibling window — sometimes one parked off-screen
    /// on another workspace, which drags AeroSpace there with it.
    ///
    /// The race can't be removed, so it is checked instead: shortly after asking, look at where
    /// focus actually landed and ask once more if it went to the wrong window of this app.
    @MainActor private func nativeFocus(_ windowId: OpaqueWindowId, allowRetry: Bool) {
        if serverArgs.isReadOnly { return }
        MacApp.focusJob?.cancel()
        MacApp.focusVerification?.cancel()
        if allowRetry { verifyFocusLanded(on: windowId) }
        // Performance optimization. If possible avoid doing AX requests
        // (important for apps which are slow at responding even such basic AX requests. E.g. Godot)
        // Beware of the macOS bug: https://github.com/nikitabobko/AeroSpace/issues/101
        //
        // `activate` focuses whichever window macOS currently considers the app's main one, which
        // is only the window being asked for when the app has exactly one. The last window AeroSpace
        // observed as focused used to be accepted as evidence too, but that records an observation,
        // and the app's main window drifts from it on its own — a background window taking a link,
        // an app reordering its own windows. Focusing a window of a multi-window app then activated
        // a different window of the same app, which reads as focus being stolen.
        if (!NSScreen.screensHaveSeparateSpaces || globalUnsortedMonitorInfos.count == 1) && windowsCount == 1 {
            activateApp(nsApp)
        } else {
            MacApp.focusJob = withWindowAsync(windowId, .cancellable) { [nsApp] window, job in
                // Raise firstly to make sure that by the time we activate the app, the window would be already on top
                try performNativeFocus(
                    job: job,
                    setMain: { window.set(Ax.isMainAttr, true) },
                    raise: { AXUIElementPerformAction(window, kAXRaiseAction as CFString) },
                    activate: { activateApp(nsApp) },
                )
            }
        }
    }

    /// Raise the window to the top of this app's z-order without activating the app (unlike nativeFocus).
    @MainActor func nativeRaise(_ windowId: OpaqueWindowId) {
        if serverArgs.isReadOnly { return }
        _ = withWindowAsync(windowId, .cancellable) { window, job in
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
    }

    /// Ask the app where focus actually landed, and ask once more if macOS restored a different
    /// window of its own. Bounded to a single retry: the second attempt runs with `allowRetry`
    /// false, so a window that genuinely refuses focus can't turn this into a loop.
    @MainActor private func verifyFocusLanded(on windowId: OpaqueWindowId) {
        MacApp.focusVerification = Task.startUnstructured { @MainActor [weak self] in
            // Long enough for the activation to have settled, short enough that a wrong window
            // never becomes something you can act on.
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            // Focus moving to a different app is the user, not this bug. Dragging them back would
            // be the very thing being fixed here.
            guard self.nsApp.isActive else { return }
            guard let landed = try? await self.getFocusedWindow(.nonCancellable),
                  landed.windowId != windowId
            else { return }
            self.nativeFocus(windowId, allowRetry: false)
        }
    }

    func setAxFrame(_ windowId: OpaqueWindowId, _ topLeft: Point?, _ size: CGSize?) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        let appName = name ?? "?"
        setFrameJobs[windowId] = withAxWindowAsync(windowId, .cancellable) { [axApp] axWindow, job in
            guard let axApp = axApp.threadGuardedOrNil else { return }
            let window = axWindow.ax
            // Writes are slow and fire kAXMoved/kAXResized, which start yet another refresh. Upstream #2369
            let current = AppBundle::getAxRect(window: window)
            let want = "\(topLeft.map { "\(Int($0.x)),\(Int($0.y))" } ?? "-") \(size.map { "\(Int($0.width))x\(Int($0.height))" } ?? "-")"
            if isFrameAlreadyApplied(current, topLeft, size) {
                frameLog("win \(windowId) \(appName) want \(want) had \(current.frameLogText) -> skip")
                return
            }
            // Fork: see PositionOnlyWrite
            if size == nil, let topLeft, axWindow.lastPositionOnlyWrite?.matches(asked: topLeft, current: current) == true {
                frameLog("win \(windowId) \(appName) want \(want) had \(current.frameLogText) -> skip (landed there last time)")
                return
            }
            axWindow.lastPositionOnlyWrite = nil
            do {
                try disableAnimations(app: axApp, job) {
                    try setFrame(window, topLeft, size, job)
                }
            } catch {
                frameLog("win \(windowId) \(appName) want \(want) had \(current.frameLogText) -> cancelled mid-write, now \(AppBundle::getAxRect(window: window).frameLogText)")
                throw error
            }
            let landed = AppBundle::getAxRect(window: window)
            if size == nil, let topLeft, let landed {
                axWindow.lastPositionOnlyWrite = PositionOnlyWrite(asked: topLeft, landed: Point(x: landed.topLeftX, y: landed.topLeftY))
            }
            frameLog("win \(windowId) \(appName) want \(want) had \(current.frameLogText) -> wrote, now \(landed.frameLogText)\(frameContext(current))")
            if let size, let landed, abs(landed.width - size.width) >= 1 || abs(landed.height - size.height) >= 1 {
                // The size didn't take: does it take later on its own (the app was busy), or never?
                nonisolated(unsafe) let late = window
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(300)) {
                    frameLog("win \(windowId) \(appName) size didn't take; 300 ms later \(AppBundle::getAxRect(window: late).frameLogText)\(frameContext(nil))")
                }
            }
        }
    }

    func setAxFrameForTermination(_ windowId: OpaqueWindowId, _ topLeft: Point?, _ size: CGSize?) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        let semaphore = DispatchSemaphore(value: 0)
        let job = withWindowAsync(windowId, .nonCancellable) { [axApp] window, job in
            guard let axApp = axApp.threadGuardedOrNil else { semaphore.signal(); return }
            try? disableAnimations(app: axApp, job) {
                try setFrame(window, topLeft, size, job)
            }
            semaphore.signal()
        }
        switch job.isCancelled {
            case true: return
            case false: semaphore.wait()
        }
    }

    func getAxWindowsCount(_ cm: CancellationMode) async throws -> Int? {
        try await thread?.runInLoop(cm) { [axApp] job in
            axApp.threadGuardedOrNil?.getIndividual(Ax.windowsAttr)?.count
        }
    }

    func getAxRect(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Rect? {
        try await withWindow(windowId, cm) { window, _ in
            AppBundle::getAxRect(window: window)
        }
    }

    func getAxRectForTermination(_ windowId: OpaqueWindowId) -> Rect? {
        let future = CompletableFuture<Rect?>()
        let job = withWindowAsync(windowId, .nonCancellable) { window, _ in
            future.complete(AppBundle::getAxRect(window: window))
        }
        return switch job.isCancelled {
            case true: nil
            case false: future.blockingGet()
        }
    }

    func isWindowHeuristic(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> Bool {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            guard let axApp = axApp.threadGuardedOrNil else { return nil }
            return window.isWindowHeuristic(axApp: axApp, appId, nsApp.activationPolicy, windowLevel)
        } == true
    }

    func getAxUiElementWindowType(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> AxUiElementWindowType {
        try await getAxUiElementWindowTypeAndReadiness(windowId, windowLevel, cm).type
    }

    /// The window type, plus whether the app actually answered the AX reads behind a `.dialog`
    /// verdict. An app that is still launching (or otherwise busy) fails reads with
    /// kAXErrorCannotComplete, which `Ax.get` flattens to nil — indistinguishable from an absent
    /// attribute. A nil subrole or fullscreen button reads as "dialog", so a busy app's normal
    /// document window would float for good. `isAxReady == false` flags that verdict as unreliable.
    func getAxUiElementWindowTypeAndReadiness(
        _ windowId: OpaqueWindowId,
        _ windowLevel: MacOsWindowLevel?,
        _ cm: CancellationMode,
    ) async throws -> (type: AxUiElementWindowType, isAxReady: Bool) {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job -> (type: AxUiElementWindowType, isAxReady: Bool)? in
            guard let axApp = axApp.threadGuardedOrNil else { return nil }
            let type = window.getWindowType(axApp: axApp, appId, nsApp.activationPolicy, windowLevel)
            guard type == .dialog else { return (type, true) }
            let isAxReady = [kAXSubroleAttribute, kAXFullScreenButtonAttribute].allSatisfy { key in
                var raw: AnyObject?
                return unsafe AXUIElementCopyAttributeValue(window, key as CFString, &raw) != .cannotComplete
            }
            return (type, isAxReady)
        } ?? (.window, true)
    }

    func isDialogHeuristic(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> Bool {
        try await withWindow(windowId, cm) { [appId] window, job in
            window.isDialogHeuristic(appId, windowLevel)
        } == true
    }

    func setNativeFullscreen(_ windowId: OpaqueWindowId, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            window.set(Ax.isFullscreenAttr, value)
        }
    }

    func setNativeMinimized(_ windowId: OpaqueWindowId, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            window.set(Ax.minimizedAttr, value)
        }
    }

    func dumpWindowAxInfo(windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> [String: Json] {
        try await withWindow(windowId, cm) { window, job in
            dumpAxRecursive(window, .window)
        } ?? [:]
    }

    func dumpAppAxInfo(_ cm: CancellationMode) async throws -> [String: Json] {
        try await thread?.runInLoop(cm) { [axApp] job in
            guard let axApp = axApp.threadGuardedOrNil else { return nil }
            return dumpAxRecursive(axApp, .app)
        } ?? [:]
    }

    func getAxTitle(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> String? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.titleAttr)
        }
    }

    func isMacosNativeFullscreen(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.isFullscreenAttr)
        }
    }

    func isMacosNativeMinimized(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.minimizedAttr)
        }
    }

    func getMacosWindowNativeState(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> MacosWindowNativeState? {
        try await withWindow(windowId, cm) { window, job in
            let (isFullscreen, isMinimized) = window.getMultiple(Ax.isFullscreenAttr, Ax.minimizedAttr)
            if isFullscreen == true { return .nativeFullscreen }
            if isMinimized == true { return .nativeMinimized }
            return .normal
        }
    }

    @MainActor func getWindowLevel(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> MacOsWindowLevel? {
        guard let nativeWindowId = windowIdMapping.forward[windowId] else { return nil }
        return try await AppBundle::getWindowLevel(forNativeId: nativeWindowId, cm)
    }

    @MainActor static func refreshAllAndGetAliveWindowIds(
        frontmostAppBundleId: String?,
    ) async throws -> [MacApp: [OpaqueWindowId: WindowLifeStatus]] {
        for app in MacApp.allAppsMap.values { // gc dead apps
            try checkCancellation(.cancellable)
            if app.nsApp.isTerminated {
                eprint("[alive-check] \(app.nsApp.idForDebug): terminated — destroying")
                await app.destroy()
            }
        }
        return try await withThrowingTaskGroup(
            of: (pid_t, [OpaqueWindowId: WindowLifeStatus]).self,
            returning: [MacApp: [OpaqueWindowId: WindowLifeStatus]].self,
        ) { group in
            func refreshTheApp(_ nsApp: NSRunningApplication) {
                group.addTask { @Sendable @MainActor in
                    let pid = nsApp.resolvedProcessIdentifier
                    guard let app = try await MacApp.getOrRegister(nsApp) else { return (pid, [:]) }
                    return (pid, try await app.refreshAndGetAliveWindowIds(frontmostAppBundleId: frontmostAppBundleId))
                }
            }
            // Register new apps
            for nsApp in NSWorkspace.shared.runningApplications {
                try checkCancellation(.cancellable)
                if nsApp.cachedActivationPolicy == .regular { // Fork: cached, see ActivationPolicyCache
                    refreshTheApp(nsApp)
                }
            }
            for app in MacApp.allAppsMap.values {
                try checkCancellation(.cancellable)
                // "About this Mac" window, TouchID, and a lot of other utility windows
                // We don't monitor them actively as we do for regular apps, but if a window of one of those utility
                // apps got focused it will end up in allAppsMap
                if app.nsApp.cachedActivationPolicy != .regular {
                    refreshTheApp(app.nsApp)
                }
            }
            var result: [MacApp: [OpaqueWindowId: WindowLifeStatus]] = [:]
            for try await (pid, windowIds) in group {
                if let app = MacApp.allAppsMap[pid] {
                    result[app] = windowIds
                }
            }
            return result
        }
    }

    @MainActor private func refreshAndGetAliveWindowIds(frontmostAppBundleId: String?) async throws -> [OpaqueWindowId: WindowLifeStatus] {
        if nsApp.isTerminated {
            await destroy()
            return [:]
        }
        guard let thread else { return [:] }
        let probed = try await thread
            .runInLoop(.cancellable) { [nsApp, windows, axApp, bgTabsScheduledForPrune] (job) -> ([UInt32: WindowLifeStatus], [UInt32: AxNativeTabGroupFingerprint])? in
                guard let known = windows.threadGuardedOrNil, let axApp = axApp.threadGuardedOrNil else { return ([:], [:]) }
                var aliveOrInvisible: [UInt32: AxWindow] = known.filter { !bgTabsScheduledForPrune.contains($0.key) }

                // Probe app liveness FIRST — a responsive app answers in <10ms; 200ms is generous.
                // nil: the app is unresponsive. Skip the per-window AX calls below (each would block for the full
                // timeout) and keep its windows as they were: dropping them re-registers them later, and
                // on-window-detected then steals focus
                AXUIElementSetMessagingTimeout(axApp, 0.2)
                let axWindows = axApp.getIndividual(Ax.windowsAttr)
                AXUIElementSetMessagingTimeout(axApp, 1.0)
                guard let axWindows else {
                    eprint("[alive-check] \(nsApp.idForDebug): AX probe failed (200ms timeout) — preserving \(aliveOrInvisible.count) window(s)")
                    return nil
                }

                var aliveWindowIds: Set<UInt32> = []
                // Second line of defence against lock screen. See the first line of defence: closedWindowsCache
                // Second and third lines of defence are technically needed only to avoid potential flickering
                if frontmostAppBundleId != lockScreenAppBundleId {
                    aliveOrInvisible = try aliveOrInvisible.filter {
                        try job.checkCancellation()
                        return $0.value.ax.containingNativeWindowId() != nil
                    }
                }

                for (id, window) in axWindows {
                    try job.checkCancellation()
                    try aliveOrInvisible.getOrRegisterAxWindow(windowId: id, window, nsApp, job)
                    aliveWindowIds.insert(id)
                }

                windows.threadGuarded = aliveOrInvisible
                return (
                    aliveOrInvisible.keys.associate(with: { it in aliveWindowIds.contains(it) ? .alive : .invisible }),
                    aliveOrInvisible.mapValues(\.fingerprint),
                )
            }
        guard var (aliveOrInvisible, fingerprints) = probed else {
            // The app didn't answer: its windows keep the life statuses of the last refresh
            var known: [OpaqueWindowId: WindowLifeStatus] = [:]
            for (id, lifeStatus) in lifeStatusesOfLastRefresh {
                known[getOrRegisterOpaqueWindowId(id)] = lifeStatus
            }
            return known
        }
        bgTabsScheduledForPrune = []
        windowsCount = aliveOrInvisible.count

        nonidempotentNativeTabSwapHeuristic(&aliveOrInvisible, fingerprints)

        var aliveOrInvisibleMap: [OpaqueWindowId: WindowLifeStatus] = [:]
        for (id, lifeStatus) in aliveOrInvisible {
            aliveOrInvisibleMap[getOrRegisterOpaqueWindowId(id)] = lifeStatus
        }
        for windowId in setFrameJobs.keys {
            if !aliveOrInvisibleMap.keys.contains(windowId) {
                setFrameJobs.removeValue(forKey: windowId)?.cancel()
            }
        }
        return aliveOrInvisibleMap
    }

    private var bgTabsScheduledForPrune: Set<UInt32> = []
    private var lifeStatusesOfLastRefresh: [UInt32: WindowLifeStatus] = [:]
    private var fingerprintsOfLastRefresh: [UInt32: AxNativeTabGroupFingerprint] = [:]
    @MainActor private func nonidempotentNativeTabSwapHeuristic(
        _ aliveOrInvisible: inout [UInt32: WindowLifeStatus],
        _ fingerprints: [UInt32: AxNativeTabGroupFingerprint],
    ) {
        let noLongerAlive = lifeStatusesOfLastRefresh.filter { (id, lifeStatus) in lifeStatus == .alive && aliveOrInvisible[id] != .alive }
        let becameAlive = aliveOrInvisible.filter { (id, lifeStatus) in lifeStatus == .alive && lifeStatusesOfLastRefresh[id] != .alive }
        if let backgroundTabId = noLongerAlive.singleOrNil()?.key,
           let frontmostTabId = becameAlive.singleOrNil()?.key,
           let backgroundTabFingerprint = fingerprintsOfLastRefresh[backgroundTabId],
           backgroundTabFingerprint == fingerprints[frontmostTabId]
        {
            let tabGroupWindowId = getOrRegisterOpaqueWindowId(backgroundTabId)
            windowIdMapping.put(tabGroupWindowId, frontmostTabId)
            aliveOrInvisible[backgroundTabId] = nil
            bgTabsScheduledForPrune.insert(backgroundTabId)
        }

        lifeStatusesOfLastRefresh = aliveOrInvisible
        fingerprintsOfLastRefresh = fingerprints
    }

    private func destroy() async {
        _ = await Task.startUnstructured { @MainActor [pid] in
            _ = MacApp.allAppsMap.removeValue(forKey: pid)
            MacApp.clearFailedRegistration(pid)
        }.result
        for (_, job) in setFrameJobs {
            job.cancel()
        }
        setFrameJobs = [:]
        thread?.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { job in CFRunLoopStop(CFRunLoopGetCurrent()) }
        thread = nil // Disallow all future job submissions
    }

    private func withWindow<T>(
        _ windowId: OpaqueWindowId,
        _ cm: CancellationMode,
        _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> T?,
    ) async throws -> T? {
        guard let nativeWindowId = windowIdMapping.forward[windowId] else { return nil }
        return try await thread?.runInLoop(cm) { [windows] job in
            guard let window = windows.threadGuardedOrNil?[nativeWindowId] else { return nil }
            return try body(window.ax, job)
        }
    }

    private func withWindowAsync(_ windowId: OpaqueWindowId, _ cm: CancellationMode, _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> ()) -> RunLoopJob {
        guard let nativeWindowId = windowIdMapping.forward[windowId] else { return .cancelled }
        return thread?.runInLoopAsync(job: RunLoopJob(cm)) { [windows] job in
            guard let window = windows.threadGuardedOrNil?[nativeWindowId] else { return }
            try? body(window.ax, job)
        } ?? .cancelled
    }

    /// Like withWindowAsync, with the window's AX-thread state as well
    private func withAxWindowAsync(_ windowId: OpaqueWindowId, _ cm: CancellationMode, _ body: @Sendable @escaping (AxWindow, RunLoopJob) throws -> ()) -> RunLoopJob {
        guard let nativeWindowId = windowIdMapping.forward[windowId] else { return .cancelled }
        return thread?.runInLoopAsync(job: RunLoopJob(cm)) { [windows] job in
            guard let window = windows.threadGuardedOrNil?[nativeWindowId] else { return }
            try? body(window, job)
        } ?? .cancelled
    }
}

func performNativeFocus(
    job: RunLoopJob,
    setMain: () -> Void,
    raise: () -> Void,
    activate: () -> Void,
) throws {
    try job.checkCancellation()
    setMain()
    // AX calls can block while another focus request cancels this job.
    try job.checkCancellation()
    raise()
    try job.checkCancellation()
    activate()
}

private func activateApp(_ nsApp: NSRunningApplication) {
    if #available(macOS 14, *) {
        nsApp.activate()
    } else {
        // Deprecated since #macos14
        nsApp.activate(options: .activateIgnoringOtherApps)
    }
}

// periphery:ignore - Equatable
private struct AxNativeTabGroupFingerprint: Equatable, Sendable {
    var axSubrole: String
    var hasCloseButton: Bool
    var hasFullscreenButton: Bool
    var hasMinimizeButton: Bool
}

private final class AxWindow {
    let windowId: UInt32
    let ax: AXUIElement
    let fingerprint: AxNativeTabGroupFingerprint
    /// Fork: only read and written on the app's AX thread. See PositionOnlyWrite
    var lastPositionOnlyWrite: PositionOnlyWrite? = nil
    // periphery:ignore
    private let axSubscriptions: [AxSubscription] // keep subscriptions in memory

    private init(windowId: UInt32, _ ax: AXUIElement, _ fingerprint: AxNativeTabGroupFingerprint, _ axSubscriptions: [AxSubscription]) {
        self.windowId = windowId
        self.ax = ax
        self.fingerprint = fingerprint
        assert(!axSubscriptions.isEmpty)
        self.axSubscriptions = axSubscriptions
    }

    static func new(windowId: UInt32, _ ax: AXUIElement, _ nsApp: NSRunningApplication, _ job: RunLoopJob) throws -> AxWindow? {
        let pid = nsApp.resolvedProcessIdentifier
        let handlers: HandlerToNotifKeyMapping = unsafe [
            (refreshObs, [kAXUIElementDestroyedNotification, kAXWindowDeminiaturizedNotification, kAXWindowMiniaturizedNotification]),
            (movedObs, [kAXMovedNotification]),
            (resizedObs, [kAXResizedNotification]),
        ]
        let subscriptions = try unsafe AxSubscription.bulkSubscribe(pid, ax, job, handlers)
        if subscriptions.isEmpty { return nil }
        // Apart from the ones above, and allowed to fail: bulkSubscribe drops them all when the app
        // refuses one notification, and refusing this one mustn't leave the window unmanaged.
        let titleSubscriptions = try unsafe AxSubscription.bulkSubscribe(pid, ax, job, [(titleChangedObs, [kAXTitleChangedNotification])])
        let (subrole, closeButton, fullscreenButton, minimizeButton) = ax.getMultiple(
            Ax.subroleAttr,
            Ax.closeButtonAttr,
            Ax.fullscreenButtonAttr,
            Ax.minimizeButtonAttr,
        )
        let fingerprint = AxNativeTabGroupFingerprint(
            axSubrole: subrole ?? "",
            hasCloseButton: closeButton != nil,
            hasFullscreenButton: fullscreenButton != nil,
            hasMinimizeButton: minimizeButton != nil,
        )
        return AxWindow(windowId: windowId, ax, fingerprint, subscriptions + titleSubscriptions)
    }
}

extension [UInt32: AxWindow] {
    @discardableResult fileprivate mutating func getOrRegisterAxWindow(
        windowId id: UInt32,
        _ axWindow: AXUIElement,
        _ nsApp: NSRunningApplication,
        _ job: RunLoopJob,
    ) throws -> AxWindow? {
        if id == 0 { return nil }
        if let existing = self[id] { return existing }
        // Delay new window detection if mouse is down
        // It helps with apps that allow dragging their tabs out to create new windows
        // https://github.com/nikitabobko/AeroSpace/issues/1001
        if isLeftMouseButtonDown { return nil }

        if let window = try AxWindow.new(windowId: id, axWindow, nsApp, job) {
            self[id] = window
            return window
        } else {
            return nil
        }
    }
}

private func getAxRect(window: AXUIElement) -> Rect? {
    let (topLeftCorner, size) = window.getMultiple(Ax.topLeftCornerAttr, Ax.sizeAttr)
    guard let topLeftCorner, let size else { return nil }
    return Rect(topLeftX: topLeftCorner.x, topLeftY: topLeftCorner.y, width: size.width, height: size.height)
}

/// One AX read for both. AX frames are whole points while layout can ask for fractions
private func isFrameAlreadyApplied(_ current: Rect?, _ topLeft: Point?, _ size: CGSize?) -> Bool {
    guard let current else { return false }
    func isClose(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 1 }
    if let topLeft, !isClose(current.topLeftX, topLeft.x) || !isClose(current.topLeftY, topLeft.y) { return false }
    if let size, !isClose(current.width, size.width) || !isClose(current.height, size.height) { return false }
    return true
}

private func setFrame(_ window: AXUIElement, _ topLeft: Point?, _ size: CGSize?, _ job: RunLoopJob) throws {
    // Set size and then the position. The order is important https://github.com/nikitabobko/AeroSpace/issues/143
    //                                                        https://github.com/nikitabobko/AeroSpace/issues/335
    if let size { window.set(Ax.sizeAttr, size) }
    try job.checkCancellation()
    if let topLeft { window.set(Ax.topLeftCornerAttr, topLeft) } else { return }
    try job.checkCancellation()
    if let size { window.set(Ax.sizeAttr, size) }
}

// Some undocumented magic
// References: https://github.com/koekeishiya/yabai/commit/3fe4c77b001e1a4f613c26f01ea68c0f09327f3a
//             https://github.com/rxhanson/Rectangle/pull/285
private func disableAnimations<T>(app: AXUIElement, _ job: RunLoopJob, _ body: () throws -> T) throws -> T {
    let wasEnabled = app.getIndividual(Ax.enhancedUserInterfaceAttr) == true
    if wasEnabled {
        app.set(Ax.enhancedUserInterfaceAttr, false)
    }
    defer {
        if wasEnabled {
            app.set(Ax.enhancedUserInterfaceAttr, true)
        }
    }
    try job.checkCancellation()
    return try body()
}

// Fork, temporary: every frame AeroSpace asks a window for, what the window reported before, and whether the write
// happened. To find why a window dropped across monitors keeps a wrong size. Remove once that is fixed
private let frameLogQueue = DispatchQueue(label: "aerospace.frame-log")
private let frameLogFile: FileHandle? = {
    if isUnitTest { return nil }
    let path = "/tmp/aerospace-frames.log"
    FileManager.default.createFile(atPath: path, contents: nil)
    return FileHandle(forWritingAtPath: path)
}()

private func frameLog(_ msg: String) {
    let now = Date()
    frameLogQueue.async {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        frameLogFile?.write(Data("\(formatter.string(from: now)) \(msg)\n".utf8))
    }
}

/// Is the mouse button down, and which display holds the middle of the window before the write
private func frameContext(_ before: Rect?) -> String {
    let mouseDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
    var display = "?"
    if let before {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        let center = CGPoint(x: before.topLeftX + before.width / 2, y: before.topLeftY + before.height / 2)
        if unsafe CGGetDisplaysWithPoint(center, 1, &id, &count) == .success, count > 0 {
            display = "\(id) \(CGDisplayPixelsWide(id))px wide"
        }
    }
    return " [mouse \(mouseDown ? "DOWN" : "up"), middle was on display \(display)]"
}

extension Optional<Rect> {
    fileprivate var frameLogText: String {
        guard let r = self else { return "nil" }
        return "\(Int(r.topLeftX)),\(Int(r.topLeftY)) \(Int(r.width))x\(Int(r.height))"
    }
}
