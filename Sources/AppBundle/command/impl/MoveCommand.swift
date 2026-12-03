import AppKit
import Common

struct MoveCommand: Command {
    let args: MoveCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = true

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        let direction = args.direction.val
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        guard let currentWindow = target.windowOrNil else {
            return .fail(io.err(noWindowIsFocused))
        }
        if await shouldFailBecauseFullscreen_nonCancellable(
            window: currentWindow,
            failIfFullscreen: args.failIfFullscreen,
            failIfMacosNativeFullscreen: args.failIfMacosNativeFullscreen,
        ) {
            return .fail
        }
        let result: BinaryExitCode
        switch currentWindow.windowParentCases {
            case nil: result = .fail
            case .tilingContainer(let parent):
                guard let indexOfCurrent = currentWindow.ownIndex(in: .all) else { return .fail(io.err(bugPrompt())) }
                if parent.orientation == direction.orientation,
                   let siblingIndex = parent.inhabitedSiblingIndex(of: indexOfCurrent, in: direction)
                {
                    switch parent.children[siblingIndex].tilingTreeNodeCasesOrDie().resolvedThroughMustBeFlattenedRecursive() {
                        case .tilingContainer(let topLevelSiblingTargetContainer):
                            result = deepMoveIn(window: currentWindow, into: topLevelSiblingTargetContainer, moveDirection: direction, io)
                        case .window: // "swap windows"
                            let prevBinding = currentWindow.unbindFromParent()
                            currentWindow.bind(to: parent, adaptiveWeight: prevBinding.adaptiveWeight, index: siblingIndex)
                            result = .succ
                    }
                } else {
                    let outOfLevelTarget = currentWindow.closestParent(hasInhabitedChildrenInDirection: direction, withLayout: nil)
                    if config.enableNormalizationBinaryTree, outOfLevelTarget == nil {
                        // Binary-tree normalization makes "move out" at the workspace edge futile: it
                        // re-nests the window immediately, so it can never bubble up to the root edge
                        // that crosses to an adjacent monitor. Treat an edge move as hitting the
                        // workspace boundary directly (e.g. crossing monitors with all-monitors-outer-frame).
                        result = hitWorkspaceBoundaries(currentWindow, target.workspace, io, args, direction, env)
                    } else {
                        result = moveOut(tilingWindow: currentWindow, direction: direction, io, args, env)
                    }
                }
            case .floatingWindowsContainer: // floating window
                result = .fail(io.err("moving floating windows isn't yet supported")) // todo
            case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer:
                result = .fail(io.err(moveOutMacosUnconventionalWindow))
            case .macosPopupWindowsContainer:
                result = .fail(io.err(bugPrompt())) // Impossible
        }
        if result == .succ {
            currentWindow.nodeWorkspace?.rootTilingContainer.reveal(currentWindow, preferRightPane: false)
        }
        return result
    }
}

/// - Parameter section: workspace-sections: the section that is the workspace's edge, which gets an implicit container
@MainActor private func hitWorkspaceBoundaries(
    _ window: Window,
    _ workspace: Workspace,
    _ io: CmdIo,
    _ args: MoveCmdArgs,
    _ direction: CardinalDirection,
    _ env: CmdEnv,
    section: TilingContainer? = nil,
) -> BinaryExitCode {
    switch args.boundaries {
        case .workspace:
            switch args.boundariesAction {
                case .stop: return .succ
                case .fail: return .fail
                case .createImplicitContainer:
                    return .from(bool: createImplicitContainerAndMoveWindow(window, workspace, direction, io, section: section))
                case .createImplicitContainerOrFail:
                    return createImplicitContainerAndMoveWindowOrFail(window, workspace, direction, io, section: section)
            }
        case .allMonitorsOuterFrame:
            guard let (monitors, index) = window.nodeMonitorInfo?.findRelativeMonitor(inDirection: direction) else {
                return .fail(io.err("Should never happen. Can't find the current monitor"))
            }

            if monitors.indices.contains(index) {
                let moveNodeToMonitorArgs = MoveNodeToMonitorCmdArgs(target: .direction(direction))
                    .with(\.windowId, window.windowId)
                    .with(\.focusFollowsWindow, globalFocus.windowOrNil == window)

                return MoveNodeToMonitorCommand(args: moveNodeToMonitorArgs).run(env, io)
            } else {
                return hitAllMonitorsOuterFrameBoundaries(window, workspace, args, direction, io, section: section)
            }
    }
}

@MainActor private func hitAllMonitorsOuterFrameBoundaries(
    _ window: Window,
    _ workspace: Workspace,
    _ args: MoveCmdArgs,
    _ direction: CardinalDirection,
    _ io: CmdIo,
    section: TilingContainer? = nil,
) -> BinaryExitCode {
    switch args.boundariesAction {
        case .stop: return .succ
        case .fail: return .fail
        case .createImplicitContainer:
            return .from(bool: createImplicitContainerAndMoveWindow(window, workspace, direction, io, section: section))
        case .createImplicitContainerOrFail:
            return createImplicitContainerAndMoveWindowOrFail(window, workspace, direction, io, section: section)
    }
}

private let moveOutMacosUnconventionalWindow = "moving macOS fullscreen, minimized windows and windows of hidden apps isn't yet supported. This behavior is subject to change"

@MainActor private func moveOut(
    tilingWindow window: Window,
    direction: CardinalDirection,
    _ io: CmdIo,
    _ args: MoveCmdArgs,
    _ env: CmdEnv,
) -> BinaryExitCode {
    let proposedSibling = window.parents.first(where: { proposedSibling in
        // workspace-sections: a window moves out of its section only to the next section
        if (proposedSibling as? TilingContainer)?.section != nil { return true }
        return switch proposedSibling.parent?.cases {
            case .tilingContainer(let proposedParent):
                switch proposedParent.lifeStatus {
                    case .alive: proposedParent.orientation == direction.orientation
                    case .mustBeFlattened, .deadOrInvisible: false
                }
            // Stop searching: we have hit the workspace
            case nil, .workspace: true
            // Impossible: tilingContainer's parent can only be a workspace or tilingContainer
            case .floatingWindowsContainer,
                 .macosMinimizedWindowsContainer,
                 .monitor,
                 .workspacesContainer,
                 .macosFullscreenWindowsContainer,
                 .macosHiddenAppsWindowsContainer,
                 .macosPopupWindowsContainer: true
        }
    }) as? TilingContainer
    guard let proposedSibling else { return .fail(io.err(bugPrompt())) } // Impossible
    if proposedSibling.section != nil {
        return moveOutOfSection(window, proposedSibling, direction, io, args, env)
    }
    switch proposedSibling.tilingContainerParentCases {
        case .unbound: return .fail
        case .tilingContainer(let parent):
            check(parent.orientation == direction.orientation)
            guard let ownIndex = proposedSibling.ownIndex(in: .all) else { return .fail(io.err(bugPrompt())) }
            window.bind(to: parent, adaptiveWeight: WEIGHT_AUTO, index: ownIndex + direction.insertionOffset)
            return .succ
        case .workspace(let parent):
            return hitWorkspaceBoundaries(window, parent, io, args, direction, env)
    }
}

/// workspace-sections: across the row, the window goes to the next section, and starts it if it holds no windows. Past
/// the outer sections, and up or down, the section is the workspace's edge
@MainActor private func moveOutOfSection(
    _ window: Window,
    _ section: TilingContainer,
    _ direction: CardinalDirection,
    _ io: CmdIo,
    _ args: MoveCmdArgs,
    _ env: CmdEnv,
) -> BinaryExitCode {
    guard let workspace = section.nodeWorkspace, let sections = workspace.sections,
          let index = section.section.flatMap(sections.index(of:))
    else { return .fail(io.err(bugPrompt())) }
    let next = index + direction.focusOffset
    if direction.orientation == .h, sections.sections.indices.contains(next) {
        let name = sections.sections[next].name
        if let container = workspace.sectionContainer(named: name) {
            if container.orientation == direction.orientation {
                // Side by side: at the end the window crossed. deepMoveIn would put it at index 0, the far end of a
                // section to the left
                window.bind(to: container, adaptiveWeight: WEIGHT_AUTO, index: direction.isPositive ? 0 : INDEX_BIND_LAST)
                return .succ
            }
            return deepMoveIn(window: window, into: container, moveDirection: direction, io)
        }
        window.bind(to: workspace.makeSection(name), adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        return .succ
    }
    return hitWorkspaceBoundaries(window, workspace, io, args, direction, env, section: section)
}

@MainActor private func createImplicitContainerAndMoveWindowOrFail(
    _ window: Window,
    _ workspace: Workspace,
    _ direction: CardinalDirection,
    _ io: CmdIo,
    section: TilingContainer? = nil,
) -> BinaryExitCode {
    if !config.enableNormalizationFlattenContainers {
        io.out("Tip: create-implicit-container-or-fail will never cause the move command to fail since enable-normalization-flatten-containers is disabled")
        return .from(bool: createImplicitContainerAndMoveWindow(window, workspace, direction, io, section: section))
    }
    if let section {
        let prevOrientation = section.orientation
        let prevChildren = section.children
        createImplicitContainer(in: section, window, direction)
        workspace.normalizeContainers()
        return section.orientation == prevOrientation && section.children == prevChildren ? .fail : .succ
    }
    let prevRoot = workspace.rootTilingContainer
    let prevOrientation = prevRoot.orientation
    let prevChildren = prevRoot.children
    guard createImplicitContainerAndMoveWindow(window, workspace, direction, io) else { return .fail }
    workspace.normalizeContainers()
    let newRoot = workspace.rootTilingContainer
    if newRoot.orientation == prevOrientation && newRoot.children.count == prevChildren.count && zip(newRoot.children, prevChildren).allSatisfy({ $0 === $1 }) {
        return .fail
    }
    return .succ
}

@MainActor private func createImplicitContainerAndMoveWindow(
    _ window: Window,
    _ workspace: Workspace,
    _ direction: CardinalDirection,
    _ io: CmdIo,
    section: TilingContainer? = nil,
) -> Bool {
    if let section {
        createImplicitContainer(in: section, window, direction)
        return true
    }
    let prevRoot = workspace.rootTilingContainer
    if prevRoot.layout == .scrolling {
        io.err("move --boundaries-action create-implicit-container doesn't support the scrolling layout")
        return false
    }
    prevRoot.unbindFromParent()
    // Force tiles layout
    _ = TilingContainer(parent: workspace, adaptiveWeight: WEIGHT_AUTO, direction.orientation, .tiles, index: 0)
    check(prevRoot != workspace.rootTilingContainer)
    prevRoot.bind(to: workspace.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: 0)
    window.bind(to: workspace.rootTilingContainer, adaptiveWeight: WEIGHT_AUTO, index: direction.insertionOffset)
    return true
}

/// workspace-sections: the section is the workspace's edge. It gets the new level the root would get, in place: a
/// section is never replaced
@MainActor private func createImplicitContainer(in section: TilingContainer, _ window: Window, _ direction: CardinalDirection) {
    let content = TilingContainer(parent: section, adaptiveWeight: WEIGHT_AUTO, section.orientation, section.layout, index: 0)
    for child in section.children where child != content {
        let binding = child.unbindFromParent()
        child.bind(to: content, adaptiveWeight: binding.adaptiveWeight, index: INDEX_BIND_LAST)
    }
    section.layout = .tiles // Like a new root
    section.setOrientation(direction.orientation)
    window.bind(to: section, adaptiveWeight: WEIGHT_AUTO, index: direction.insertionOffset)
}

@MainActor func deepMoveIn(window: Window, into container: TilingContainer, moveDirection: CardinalDirection, _ io: CmdIo) -> BinaryExitCode {
    let deepTarget = container.tilingTreeNodeCasesOrDie().findDeepMoveInTargetRecursive(moveDirection.orientation)
    switch deepTarget {
        case .tilingContainer(let deepTarget):
            window.bind(to: deepTarget, adaptiveWeight: WEIGHT_AUTO, index: 0)
        case .window(let deepTarget):
            guard let (parent, deepTargetIndex) = deepTarget.nearestAliveTilingParent() else { return .fail(io.err(bugPrompt())) }
            window.bind(to: parent, adaptiveWeight: WEIGHT_AUTO, index: deepTargetIndex + 1)
    }
    return .succ
}

extension TilingTreeNodeCases {
    @MainActor fileprivate func findDeepMoveInTargetRecursive(_ orientation: Orientation) -> TilingTreeNodeCases {
        switch self {
            case .window:
                self
            case .tilingContainer(let container):
                switch container.lifeStatus {
                    case .alive where container.orientation == orientation:
                        .tilingContainer(container)
                    // A tabs container takes the window as one more tab
                    case .alive where container.layout == .tabs:
                        .tilingContainer(container)
                    case .alive, .mustBeFlattened:
                        container.mostRecentInhabitedChild.orDie("Inhabited containers must have at least one inhabited child")
                            .tilingTreeNodeCasesOrDie()
                            .findDeepMoveInTargetRecursive(orientation)
                    case .deadOrInvisible:
                        die("Tombstone containers are skipped by the callers")
                }
        }
    }
}

func shouldFailBecauseFullscreen_nonCancellable(
    window: Window,
    failIfFullscreen: Bool,
    failIfMacosNativeFullscreen: Bool,
) async -> Bool {
    if failIfFullscreen && window.isFullscreen {
        return true
    }
    if failIfMacosNativeFullscreen {
        if true == (try? await window.isMacosFullscreen(.nonCancellable)) {
            return true
        }
    }
    return false
}
