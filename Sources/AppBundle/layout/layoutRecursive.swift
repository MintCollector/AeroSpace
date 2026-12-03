import AppKit
import Common

extension Workspace {
    @MainActor
    func layoutWorkspace() async throws -> [TabHeaderSnapshot] {
        if isEffectivelyEmpty { return [] }
        let rect = workspaceMonitorInfo.visibleRectPaddedByOuterGaps(forWorkspace: name)
        let context = LayoutContext(self)
        // If monitors are aligned vertically and the monitor below has smaller width, then macOS may not allow the
        // window on the upper monitor to take full width. rect.height - 1 resolves this problem
        // But I also faced this problem in monitors horizontal configuration. ¯\_(ツ)_/¯
        try await layoutRecursive(rect.topLeftCorner, width: rect.width, height: rect.height - 1, virtual: rect, context)
        return context.tabHeaderSnapshots
    }
}

extension TreeNode {
    @MainActor
    fileprivate func layoutRecursive(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        let physicalRect = Rect(topLeftX: point.x, topLeftY: point.y, width: width, height: height)
        switch nodeCases {
            case .monitor(let it):
                try await it.getWorkspacesContainerOrCreate().getVisibleWorkspaceOrCreate(parent: it)
                    .layoutRecursive(point, width: width, height: height, virtual: virtual, context)
            case .workspacesContainer: die()
            case .workspace(let workspace):
                lastAppliedLayoutPhysicalRect = physicalRect
                lastAppliedLayoutVirtualRect = virtual
                try await workspace.rootTilingContainer.layoutRecursive(point, width: width, height: height, virtual: virtual, context)
                try await workspace.floatingWindowsContainer.layoutRecursive(point, width: width, height: height, virtual: virtual, context)
            case .floatingWindowsContainer(let container):
                let windows = container.children.filterIsInstance(of: Window.self).filter { !$0.isAwaitingOnWindowDetected }
                // Unhide first: a window hidden in the corner would report the corner as its rect
                for window in windows { window.unhideFromCorner() }
                // todo make it parallel among different workspaces. Get rid of 'try await'
                let cm = CancellationMode.cancellable
                let rects = try await windows.mapConcurrentlyOnMain(cm) { try await $0.getAxRect(cm) } // Probably not idempotent
                for (window, windowRect) in zip(windows, rects) {
                    window.lastAppliedLayoutPhysicalRect = nil
                    window.lastAppliedLayoutVirtualRect = nil
                    window.layoutFloatingWindow(context, windowRect)
                }
            case .window(let window):
                if window.isAwaitingOnWindowDetected { break }
                if window.windowId != currentlyManipulatedWithMouseWindowId {
                    window.unhideFromCorner()
                    lastAppliedLayoutVirtualRect = virtual
                    if window.isFullscreen && window == context.workspace.rootTilingContainer.mostRecentWindowRecursive {
                        lastAppliedLayoutPhysicalRect = nil
                        window.layoutFullscreen(context)
                    } else {
                        lastAppliedLayoutPhysicalRect = Rect(topLeftX: point.x, topLeftY: point.y, width: width, height: height)
                        window.isFullscreen = false
                        window.setAxFrame(point, CGSize(width: width, height: height))
                    }
                }
            case .tilingContainer(let container):
                lastAppliedLayoutPhysicalRect = physicalRect
                lastAppliedLayoutVirtualRect = virtual
                if let sections = container.rowSections {
                    for f in container.sectionFrames(point, height: height, virtual: virtual,
                                                     gaps: context.resolvedGaps, sections: sections)
                    {
                        try await f.child.layoutRecursive(f.point, width: f.width, height: f.height, virtual: f.virtual, context)
                    }
                    return
                }
                // Restore every page/tab as overlapping windows without changing their saved layout or weights.
                let layout = !TrayMenuModel.shared.isEnabled && (container.layout == .scrolling || container.layout == .tabs)
                    ? Layout.accordion : container.layout
                switch layout {
                    case .tiles:
                        try await container.layoutTiles(point, width: width, height: height, virtual: virtual, context)
                    case .accordion:
                        try await container.layoutAccordion(point, width: width, height: height, virtual: virtual, context)
                    case .scrolling:
                        try await container.layoutScrolling(point, width: width, height: height, virtual: virtual, context)
                    case .tabs:
                        try await container.layoutTabs(point, width: width, height: height, virtual: virtual, context)
                }
            case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer,
                 .macosPopupWindowsContainer, .macosHiddenAppsWindowsContainer:
                return // Nothing to do for weirdos
        }
    }
}

extension Window {
    @MainActor
    fileprivate func layoutFloatingWindow(_ context: LayoutContext, _ windowRect: Rect?) {
        let workspace = context.workspace
        let currentMonitor = windowRect?.center.monitorApproximation
        // Dialogs can inherit an off-screen position even when they belong to the active workspace.
        if let currentMonitor, let windowRect,
           workspace != currentMonitor.visibleWorkspace || (!isLeftMouseButtonDown && !currentMonitor.visibleRect.contains(windowRect.center))
        {
            let windowTopLeftCorner = windowRect.topLeftCorner
            let xProportion = (windowTopLeftCorner.x - currentMonitor.visibleRect.topLeftX) / currentMonitor.visibleRect.width
            let yProportion = (windowTopLeftCorner.y - currentMonitor.visibleRect.topLeftY) / currentMonitor.visibleRect.height

            let workspaceRect = workspace.workspaceMonitorInfo.visibleRect
            var newX = workspaceRect.topLeftX + xProportion * workspaceRect.width
            var newY = workspaceRect.topLeftY + yProportion * workspaceRect.height

            let windowWidth = windowRect.width
            let windowHeight = windowRect.height
            newX = newX.coerce(in: workspaceRect.minX ... max(workspaceRect.minX, workspaceRect.maxX - windowWidth))
            newY = newY.coerce(in: workspaceRect.minY ... max(workspaceRect.minY, workspaceRect.maxY - windowHeight))

            setAxFrame(Point(x: newX, y: newY), nil)
        }
        if isFullscreen {
            layoutFullscreen(context)
            isFullscreen = false
        }
    }

    @MainActor
    fileprivate func layoutFullscreen(_ context: LayoutContext) {
        let monitorRect = noOuterGapsInFullscreen
            ? context.workspace.workspaceMonitorInfo.visibleRect
            : context.workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps(forWorkspace: context.workspace.name)
        setAxFrame(monitorRect.topLeftCorner, CGSize(width: monitorRect.width, height: monitorRect.height))
    }
}

extension TilingContainer {
    /// Children that take part in the layout: the inhabited ones (upstream's native-tab tombstones take no space).
    /// Windows still awaiting their `on-window-detected` callbacks are left out too: reserving space for a window that
    /// is about to be moved elsewhere makes its siblings jump, and the space is handed back a moment later.
    @MainActor
    private var layoutChildren: [TreeNode] {
        inhabitedChildren.filter { ($0 as? Window)?.isAwaitingOnWindowDetected != true }
    }

    struct ChildFrame {
        let child: TreeNode
        let point: Point
        let width: CGFloat
        let height: CGFloat
        let virtual: Rect
        /// Weight along the container orientation after normalization (tiles only)
        let weight: CGFloat
    }

    /// Where each child of a `tiles` container goes. Pure: weights are read, not normalized in place.
    /// The caller applies `weight` when it is laying out for real.
    @MainActor
    func tileFrames(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect,
                    gaps: ResolvedGaps, maxWindowWidth: CGFloat?) -> [ChildFrame]
    {
        var point = point
        var virtualPoint = virtual.topLeftCorner
        let effectiveChildren = layoutChildren

        guard let delta = ((orientation == .h ? width : height) - CGFloat(effectiveChildren.sumOfDouble { $0.getWeight(orientation) }))
            .div(effectiveChildren.count) else { return [] }

        let lastIndex = effectiveChildren.indices.last
        let rawGap = gaps.inner.get(orientation).toDouble()

        // Center clamped children as a group so excess space goes to outer edges
        if orientation == .h, let maxWidth = maxWindowWidth, maxWidth > 0 {
            var totalOccupied: CGFloat = 0
            for (i, child) in effectiveChildren.enumerated() {
                let adjustedWeight = CGFloat(child.getWeight(orientation) + delta)
                let gap = rawGap - (i == 0 ? rawGap / 2 : 0) - (i == lastIndex ? rawGap / 2 : 0)
                totalOccupied += min(adjustedWeight, maxWidth + gap)
            }
            point = Point(x: point.x + (width - totalOccupied) / 2, y: point.y)
        }

        var frames: [ChildFrame] = []
        for (i, child) in effectiveChildren.enumerated() {
            let weight = child.getWeight(orientation) + delta
            let gap = rawGap - (i == 0 ? rawGap / 2 : 0) - (i == lastIndex ? rawGap / 2 : 0)

            var childWidth = orientation == .h ? weight - gap : width
            if orientation == .h, let maxWidth = maxWindowWidth, maxWidth > 0, childWidth > maxWidth {
                childWidth = maxWidth
            }

            frames.append(ChildFrame(
                child: child,
                point: i == 0 ? point : point.addingOffset(orientation, rawGap / 2),
                width: childWidth,
                height: orientation == .v ? weight - gap : height,
                virtual: Rect(
                    topLeftX: virtualPoint.x,
                    topLeftY: virtualPoint.y,
                    width: orientation == .h ? weight : width,
                    height: orientation == .v ? weight : height,
                ),
                weight: weight,
            ))
            virtualPoint = orientation == .h ? virtualPoint.addingXOffset(weight) : virtualPoint.addingYOffset(weight)
            if orientation == .h, let maxWidth = maxWindowWidth, maxWidth > 0 {
                point = point.addingXOffset(min(weight, maxWidth + gap))
            } else {
                point = orientation == .h ? point.addingXOffset(weight) : point.addingYOffset(weight)
            }
        }
        return frames
    }

    /// Where each section of the row of sections goes (workspace-sections). The row is cut by the sections' widths. An
    /// empty section that collapses gives its width to the default section, one that doesn't keeps an empty slot
    /// (`WorkspaceSections.slots`). Slots are apart by the inner gap, like tiles. The row's width is `virtual`'s. Pure
    @MainActor
    func sectionFrames(_ point: Point, height: CGFloat, virtual: Rect, gaps: ResolvedGaps,
                       sections: WorkspaceSections) -> [ChildFrame]
    {
        var shown: [String: TilingContainer] = [:]
        for case let container as TilingContainer in children where !container.layoutChildren.isEmpty {
            if let name = container.section { shown[name] = container }
        }
        let slots = sections.slots(in: virtual, shown: Set(shown.keys))
        let rawGap = gaps.inner.get(.h).toDouble()
        return slots.indices.compactMap { i in
            guard let container = shown[slots[i].section.name] else { return nil }
            let left = i == 0 ? 0 : rawGap / 2
            let right = i == slots.indices.last ? 0 : rawGap / 2
            let slot = slots[i].rect
            return ChildFrame(
                child: container,
                point: Point(x: point.x + slot.topLeftX - virtual.topLeftX + left, y: point.y),
                width: slot.width - left - right,
                height: height,
                virtual: slot,
                weight: slot.width,
            )
        }
    }

    /// Where each child of an `accordion` container goes. Pure.
    @MainActor
    func accordionFrames(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect) -> [ChildFrame] {
        guard let mostRecentChild = mostRecentInhabitedChild else { return [] }
        let children = layoutChildren
        let mruIndex: Int = children.firstIndex { $0 === mostRecentChild } ?? 0
        let padding = CGFloat(config.accordionPadding)
        return children.enumerated().map { index, child in
            let (lPadding, rPadding): (CGFloat, CGFloat) = switch index {
                case 0 where inhabitedChildren.count == 1: (0, 0)
                case 0:                                    (0, padding)
                case inhabitedChildren.indices.last:       (padding, 0)
                case mruIndex - 1:                         (0, 2 * padding)
                case mruIndex + 1:                         (2 * padding, 0)
                default:                                   (padding, padding)
            }
            return switch orientation {
                case .h: ChildFrame(child: child, point: point + Point(x: lPadding, y: 0),
                                    width: width - rPadding - lPadding, height: height, virtual: virtual, weight: 0)
                case .v: ChildFrame(child: child, point: point + Point(x: 0, y: lPadding),
                                    width: width, height: height - lPadding - rPadding, virtual: virtual, weight: 0)
            }
        }
    }

    @MainActor
    fileprivate func layoutTiles(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        for f in tileFrames(point, width: width, height: height, virtual: virtual,
                            gaps: context.resolvedGaps, maxWindowWidth: context.maxWindowWidth)
        {
            f.child.setWeight(orientation, f.weight)
            try await f.child.layoutRecursive(f.point, width: f.width, height: f.height, virtual: f.virtual, context)
        }
    }

    @MainActor
    fileprivate func layoutAccordion(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        for f in accordionFrames(point, width: width, height: height, virtual: virtual) {
            try await f.child.layoutRecursive(f.point, width: f.width, height: f.height, virtual: f.virtual, context)
        }
    }

    @MainActor
    fileprivate func layoutScrolling(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        clampScrollingIndex()
        let pages = inhabitedChildren
        switch pages.count {
            case 0:
                return
            case 1:
                try await pages[0].layoutRecursive(point, width: width, height: height, virtual: virtual, context)
            default:
                let rawGap = context.resolvedGaps.inner.horizontal.toDouble()
                let peek = resolvedScrollingPeekWidth(viewportWidth: width, gap: rawGap, context)
                let pageWidth = (width - peek) / 2
                let lastVisibleIndex = scrollingIndex + (peek > 0 ? 2 : 1)
                for (index, child) in pages.enumerated() {
                    // Park every page beyond the peek to avoid spilling onto adjacent monitors.
                    guard index >= scrollingIndex && index <= lastVisibleIndex else {
                        try await child.hideSubtree(in: context.hideCorner)
                        continue
                    }
                    let virtualX = virtual.topLeftX + CGFloat(index) * pageWidth
                    let physicalX = point.x + CGFloat(index - scrollingIndex) * pageWidth
                    let lPadding = index == scrollingIndex ? 0 : rawGap / 2
                    let rPadding = index == lastVisibleIndex ? 0 : rawGap / 2
                    try await child.layoutRecursive(
                        Point(x: physicalX + lPadding, y: point.y),
                        width: pageWidth - lPadding - rPadding,
                        height: height,
                        virtual: Rect(topLeftX: virtualX, topLeftY: virtual.topLeftY, width: pageWidth, height: height),
                        context,
                    )
                }
        }
    }

    @MainActor
    private func resolvedScrollingPeekWidth(viewportWidth: CGFloat, gap: CGFloat, _ context: LayoutContext) -> CGFloat {
        let peek = CGFloat(config.scrollingPeekWidth)
        let pageWidth = (viewportWidth - peek) / 2
        // Invalid geometry keeps the original two-page layout. The gap must leave a visible sliver,
        // and each full page must remain wider than both the peek and its padding.
        guard scrollingIndex + 2 < inhabitedChildren.count,
              !context.suppressScrollingPeek,
              gap >= 0,
              peek > gap / 2,
              pageWidth > max(peek, gap)
        else { return 0 }
        return peek
    }

    @MainActor
    fileprivate func layoutTabs(_ point: Point, width: CGFloat, height: CGFloat, virtual: Rect, _ context: LayoutContext) async throws {
        guard let activeChild = mostRecentChild ?? children.first else { return }
        let headerHeight = TabHeaderMetrics.height
        let hasVisibleHeader = width >= TabHeaderMetrics.minTabWidth && height > headerHeight + 1
        let headerFrame = Rect(topLeftX: point.x, topLeftY: point.y, width: width, height: hasVisibleHeader ? headerHeight : 0)
        if hasVisibleHeader {
            let availableWidth = max(0, width - 2 * TabHeaderMetrics.horizontalPadding)
            let spacingCount = max(0, children.count - 1)
            let itemWidth = max(
                1,
                (availableWidth - CGFloat(spacingCount) * TabHeaderMetrics.itemSpacing) / CGFloat(max(1, children.count)),
            )
            var cursorX = TabHeaderMetrics.horizontalPadding
            var items: [TabHeaderItem] = []
            for (index, child) in children.enumerated() {
                guard let targetWindow = child.tabHeaderTargetWindow(),
                      let title = try await child.tabHeaderTitle()
                else { continue }
                let remaining = max(0, width - cursorX - TabHeaderMetrics.horizontalPadding)
                let currentWidth = min(itemWidth, remaining)
                if currentWidth <= 0 { break }
                let itemFrame = Rect(
                    topLeftX: cursorX,
                    topLeftY: TabHeaderMetrics.verticalPadding,
                    width: currentWidth,
                    height: headerHeight - 2 * TabHeaderMetrics.verticalPadding,
                )
                let closeButtonFrame = Rect(
                    topLeftX: max(
                        itemFrame.minX,
                        itemFrame.maxX - TabHeaderMetrics.closeButtonTrailingInset - TabHeaderMetrics.closeButtonSize,
                    ),
                    topLeftY: itemFrame.topLeftY + (itemFrame.height - TabHeaderMetrics.closeButtonSize) / 2,
                    width: min(TabHeaderMetrics.closeButtonSize, itemFrame.width),
                    height: min(TabHeaderMetrics.closeButtonSize, itemFrame.height),
                )
                let titleMaxX = max(itemFrame.minX, closeButtonFrame.minX - TabHeaderMetrics.closeButtonLeadingSpacing)
                let titleFrame = Rect(
                    topLeftX: itemFrame.topLeftX,
                    topLeftY: itemFrame.topLeftY,
                    width: max(0, titleMaxX - itemFrame.topLeftX),
                    height: itemFrame.height,
                )
                items.append(
                    TabHeaderItem(
                        id: "\(ObjectIdentifier(self).debugDescription)-\(index)-\(targetWindow.windowId)",
                        targetWindow: targetWindow,
                        title: title,
                        frame: itemFrame,
                        titleFrame: titleFrame,
                        closeButtonFrame: closeButtonFrame,
                        isActive: child == activeChild,
                    ),
                )
                cursorX += currentWidth + TabHeaderMetrics.itemSpacing
            }
            if !items.isEmpty {
                context.tabHeaderSnapshots.append(
                    TabHeaderSnapshot(
                        id: ObjectIdentifier(self),
                        headerFrame: headerFrame,
                        items: items,
                    ),
                )
            }
        }
        for child in children where child != activeChild {
            try await child.hideSubtree(in: context.hideCorner)
        }
        let contentPoint = hasVisibleHeader ? point + Point(x: 0, y: headerHeight) : point
        let contentHeight = hasVisibleHeader ? height - headerHeight : height
        let contentVirtual = hasVisibleHeader
            ? Rect(topLeftX: virtual.topLeftX, topLeftY: virtual.topLeftY + headerHeight, width: virtual.width, height: virtual.height - headerHeight)
            : virtual
        try await activeChild.layoutRecursive(contentPoint, width: width, height: contentHeight, virtual: contentVirtual, context)
    }
}

extension TreeNode {
    @MainActor
    fileprivate func hideSubtree(in corner: OptimalHideCorner) async throws {
        switch nodeCases {
            case .window(let window):
                try await window.hideInCorner(corner)
            case .tilingContainer(let container):
                container.lastAppliedLayoutPhysicalRect = nil
                for child in container.children {
                    try await child.hideSubtree(in: corner)
                }
            case .workspace, .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer,
                 .macosPopupWindowsContainer, .macosHiddenAppsWindowsContainer, .floatingWindowsContainer,
                 .monitor, .workspacesContainer:
                return
        }
    }
}
