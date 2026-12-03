import AppKit
import Common

struct LayoutCommand: Command {
    let args: LayoutCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = true

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        if args.forNextDetectedWindow {
            if let it = args.toggleBetween.val.singleOrNil() {
                global_layoutForNextDetectedWindow = it
                return .succ
            } else {
                return .fail(io.err(bugPrompt()))
            }
        }
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        if args.root && target.workspace.sections != nil {
            return changeSectionsLayout(target.workspace, args, io)
        }

        // `matchesDescription` needs the window itself for `.sticky`, which is a property of the
        // window rather than of its parent container.
        let targetWindow: Window? = args.root ? nil : target.windowOrNil
        // An explicit layout (e.g. an on-window-detected `layout floating`) settles the window's
        // placement, even when it is a no-op below; stop the provisional-float re-classification.
        targetWindow?.provisionalFloatDeadline = nil
        let node: ConventionalWindowParentCases
        switch targetWindow {
            case let window?:
                switch window.windowParentCases {
                    case .floatingWindowsContainer(let it):
                        node = .floatingWindowsContainer(it)
                    case .tilingContainer:
                        guard let (parent, _) = window.nearestAliveTilingParent() else { return .fail(io.err(bugPrompt())) }
                        node = .tilingContainer(parent)
                    case .macosFullscreenWindowsContainer,
                         .macosHiddenAppsWindowsContainer,
                         .macosMinimizedWindowsContainer:
                        let msg = "Can't change layout for macOS minimized, fullscreen windows or windows or hidden apps. " +
                            "This behavior is subject to change"
                        return .fail(io.err(msg))
                    case .macosPopupWindowsContainer(let it):
                        node = .macosPopupWindowsContainer(it)
                    case nil:
                        return .fail(io.err(bugPrompt()))
                }
            case nil:
                node = .tilingContainer(target.workspace.rootTilingContainer)
        }

        let targetDescription = args.toggleBetween.val.first(where: { !node.matchesDescription($0, window: targetWindow) })
            ?? args.toggleBetween.val.first.orDie()
        if node.matchesDescription(targetDescription, window: targetWindow) {
            switch args.failIfNoop {
                case true: return .fail
                case false:
                    let msg = "Already in the requested \(targetDescription.rawValue) mode. " +
                        "Tip: use --fail-if-noop to exit with non-zero exit code"
                    return .succ(io.err(msg))
            }
        }
        switch targetDescription {
            case .h_accordion:
                return changeTilingLayout(io, targetLayout: .accordion, targetOrientation: .h, node: node, window: target.windowOrNil)
            case .v_accordion:
                return changeTilingLayout(io, targetLayout: .accordion, targetOrientation: .v, node: node, window: target.windowOrNil)
            case .h_tiles:
                return changeTilingLayout(io, targetLayout: .tiles, targetOrientation: .h, node: node, window: target.windowOrNil)
            case .v_tiles:
                return changeTilingLayout(io, targetLayout: .tiles, targetOrientation: .v, node: node, window: target.windowOrNil)
            case .accordion:
                return changeTilingLayout(io, targetLayout: .accordion, targetOrientation: nil, node: node, window: target.windowOrNil)
            case .tiles:
                return changeTilingLayout(io, targetLayout: .tiles, targetOrientation: nil, node: node, window: target.windowOrNil)
            case .scrolling:
                return changeTilingLayout(io, targetLayout: .scrolling, targetOrientation: .h, node: node, window: target.windowOrNil)
            case .tabs:
                return changeTilingLayout(io, targetLayout: .tabs, targetOrientation: nil, node: node, window: target.windowOrNil)
            case .horizontal:
                return changeTilingLayout(io, targetLayout: nil, targetOrientation: .h, node: node, window: target.windowOrNil)
            case .vertical:
                return changeTilingLayout(io, targetLayout: nil, targetOrientation: .v, node: node, window: target.windowOrNil)
            case .tiling:
                guard let window = target.windowOrNil else { return .fail(io.err(noWindowIsFocused)) }
                switch node {
                    case .tilingContainer:
                        return .succ // Nothing to do
                    case .floatingWindowsContainer(let container):
                        window.lastFloatingSize = (try? await window.getAxSize(.nonCancellable)) ?? window.lastFloatingSize
                        guard let workspace = container.nodeWorkspace else { return .fail(io.err(bugPrompt())) }
                        do {
                            try await window.relayoutWindow(on: workspace, .nonCancellable, forceTile: true, autoTile: true)
                        } catch {
                            return .fail(io.err(bugPrompt()))
                        }
                        return .succ
                    case .macosPopupWindowsContainer:
                        guard let workspace = target.workspace as Workspace? else { return .fail(io.err(bugPrompt())) }
                        do {
                            try await window.relayoutWindow(on: workspace, .nonCancellable, forceTile: true)
                        } catch {
                            return .fail(io.err(bugPrompt()))
                        }
                        return .succ
                }
            case .floating:
                guard let window = target.windowOrNil else { return .fail(io.err(noWindowIsFocused)) }
                let workspace = target.workspace
                window.bindAsFloatingWindow(to: workspace)
                if let size = window.lastFloatingSize { window.setAxFrame(nil, size) }
                return .succ
            case .unmanaged:
                guard let window = target.windowOrNil else { return .fail(io.err(noWindowIsFocused)) }
                window.isExplicitlyUnmanaged = true
                window.bind(to: macosPopupWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
                return .succ
            case .sticky:
                guard let window = target.windowOrNil,
                      let macWindow = window as? MacWindow else { return .fail }
                if macWindow.isSticky {
                    macWindow.isSticky = false
                } else {
                    guard node.floatingWindowsContainerOrNil != nil else { return .fail }
                    macWindow.isSticky = true
                }
                return .succ
        }
    }
}

@MainActor var global_layoutForNextDetectedWindow: LayoutCmdArgs.LayoutDescription? = nil

@MainActor private func changeTilingLayout(
    _ io: CmdIo,
    targetLayout: Layout?,
    targetOrientation: Orientation?,
    node: ConventionalWindowParentCases,
    window: Window?,
) -> BinaryExitCode {
    switch node {
        case .floatingWindowsContainer:
            return .fail(io.err("The window is non-tiling"))
        case .macosPopupWindowsContainer:
            return .fail(io.err("The window is unmanaged"))
        case .tilingContainer(let parent):
            if targetLayout == .scrolling && !parent.isRootContainer {
                return .fail(io.err("The 'scrolling' layout is only supported for workspace root containers"))
            }
            if parent.layout == .scrolling && targetLayout == nil && targetOrientation == .v {
                return .fail(io.err("The scrolling layout is always horizontal"))
            }
            let targetOrientation = targetOrientation ?? parent.orientation
            let targetLayout = targetLayout ?? parent.layout
            parent.layout = targetLayout
            parent.changeOrientation(targetOrientation)
            if targetLayout == .scrolling {
                parent.reveal(window, preferRightPane: true)
            } else {
                parent.clampScrollingIndex()
            }
            return .succ
    }
}

/// workspace-sections: `layout --root` sets every section's layout, and the layout of the sections to come. Each section
/// keeps its orientation, so only the layout (tiles, accordion, tabs) counts
@MainActor private func changeSectionsLayout(_ workspace: Workspace, _ args: LayoutCmdArgs, _ io: CmdIo) -> BinaryExitCode {
    let current = workspace.sectionsLayout
    let targetDescription = args.toggleBetween.val.first(where: { sectionLayout(of: $0) != current })
        ?? args.toggleBetween.val.first.orDie()
    guard let layout = sectionLayout(of: targetDescription) else {
        let msg = targetDescription == .horizontal || targetDescription == .vertical
            ? "Each section keeps its orientation (workspace-sections). Run 'layout horizontal|vertical' on a window of the section"
            : "'layout --root \(targetDescription.rawValue)' doesn't work with workspace-sections"
        return .fail(io.err(msg))
    }
    let sections = workspace.sectionContainers
    if (workspace.newSectionLayout ?? config.defaultRootContainerLayout) == layout && sections.allSatisfy({ $0.layout == layout }) {
        switch args.failIfNoop {
            case true: return .fail
            case false:
                return .succ(io.err("Already in the requested \(targetDescription.rawValue) mode. Tip: use --fail-if-noop to exit with non-zero exit code"))
        }
    }
    workspace.newSectionLayout = layout
    for section in sections {
        section.layout = layout
    }
    return .succ
}

/// The layout `layout --root <description>` gives every section (workspace-sections), or nil when it can't
private func sectionLayout(of description: LayoutCmdArgs.LayoutDescription) -> Layout? {
    switch description {
        case .tiles, .h_tiles, .v_tiles: .tiles
        case .accordion, .h_accordion, .v_accordion: .accordion
        case .tabs: .tabs
        case .horizontal, .vertical, .scrolling, .tiling, .floating, .unmanaged, .sticky: nil
    }
}

extension ConventionalWindowParentCases {
    fileprivate func matchesDescription(_ layout: LayoutCmdArgs.LayoutDescription, window: Window?) -> Bool {
        return switch layout {
            case .accordion:   tilingContainerOrNil?.layout == .accordion
            case .tiles:       tilingContainerOrNil?.layout == .tiles
            case .tabs:        tilingContainerOrNil?.layout == .tabs
            case .scrolling:
                tilingContainerOrNil?.parentsWithSelf.compactMap { $0 as? TilingContainer }.last?.layout == .scrolling
            case .horizontal:  tilingContainerOrNil?.orientation == .h
            case .vertical:    tilingContainerOrNil?.orientation == .v
            case .h_accordion: tilingContainerOrNil.map { $0.layout == .accordion && $0.orientation == .h } == true
            case .v_accordion: tilingContainerOrNil.map { $0.layout == .accordion && $0.orientation == .v } == true
            case .h_tiles:     tilingContainerOrNil.map { $0.layout == .tiles && $0.orientation == .h } == true
            case .v_tiles:     tilingContainerOrNil.map { $0.layout == .tiles && $0.orientation == .v } == true
            case .tiling:      tilingContainerOrNil != nil
            case .floating:    floatingWindowsContainerOrNil != nil
            case .unmanaged:   macosPopupWindowsContainerOrNil != nil
            case .sticky:      floatingWindowsContainerOrNil != nil && (window as? MacWindow)?.isSticky == true
        }
    }
}
