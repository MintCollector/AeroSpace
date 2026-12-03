extension Workspace {
    @MainActor func normalizeContainers() {
        normalizeSections()
        let root = rootTilingContainer
        root.unbindEmptyAndFlattenContainersRecursive()
        if config.enableNormalizationBinaryTree {
            root.normalizeBinaryTree(rect: workspaceMonitorInfo.visibleRectPaddedByOuterGaps(forWorkspace: name))
        } else if config.enableNormalizationOppositeOrientationForNestedContainers {
            root.normalizeOppositeOrientationForNestedContainersRecursive(parentOrientation: nil)
        }
    }
}

extension TilingContainer {
    /// This function has probably way too many responsibilities:
    /// 1. It unbinds empty containers
    /// 2. It flattens containers that contain only a single child (excluding the root container)
    /// 3. It sets correct lifeStatus values
    ///
    /// todo: It's not clear what happens with mru in this function (does mru get rewritten by the recursive calls?).
    ///       Is it O(n^2) complexity?
    @MainActor fileprivate func unbindEmptyAndFlattenContainersRecursive() {
        if isRootContainer { // Special logic for root node to keep it always bound
            // The scrolling root owns the viewport even when only one page remains, and the row of sections stays
            // a row with one section (workspace-sections)
            if let child = children.singleOrNil() as? TilingContainer, config.enableNormalizationFlattenContainers &&
                !isScrollingRoot && rowSections == nil
            {
                child.unbindFromParent()
                for grandChild in child.children {
                    let data = grandChild.unbindFromParent()
                    grandChild.bind(to: self, adaptiveWeight: data.adaptiveWeight, index: INDEX_BIND_LAST)
                }
                self.copyFrom(child) // Upstream f337d700: the root takes the child's layout
            }
            for child in children {
                (child as? TilingContainer)?.unbindEmptyAndFlattenContainersRecursive()
            }
            self.lifeStatus = .alive
        } else if let child = children.singleOrNil(), config.enableNormalizationFlattenContainers && section == nil {
            child.unbindFromParent()
            let mru = parent?.mostRecentChild
            let previousBinding = unbindFromParent() // Kill the current node
            child.bind(to: previousBinding.parent, adaptiveWeight: previousBinding.adaptiveWeight, index: previousBinding.index)
            (child as? TilingContainer)?.unbindEmptyAndFlattenContainersRecursive()
            if mru != self {
                mru?.markAsMostRecentChild()
            } else {
                child.markAsMostRecentChild()
            }
        } else if section != nil, config.enableNormalizationFlattenContainers, let child = children.singleOrNil() as? TilingContainer {
            absorb(child)
            unbindEmptyAndFlattenContainersRecursive()
        } else {
            var inhabitedChildrenCount = 0
            for child in children {
                (child as? TilingContainer)?.unbindEmptyAndFlattenContainersRecursive()
                inhabitedChildrenCount += child.tilingTreeNodeCasesOrDie().isInhabited ? 1 : 0
            }
            if children.isEmpty {
                unbindFromParent()
            }
            if section != nil {
                lifeStatus = .alive // A section is never flattened, and new windows go to it (workspace-sections)
            } else if inhabitedChildrenCount == 1 && config.enableNormalizationFlattenContainers {
                lifeStatus = .mustBeFlattened
            } else {
                lifeStatus = inhabitedChildrenCount > 0 ? .alive : .deadOrInvisible
            }
        }
    }

    /// A section with a single container takes its children, layout and orientation instead: the section can't be
    /// replaced (workspace-sections)
    @MainActor private func absorb(_ child: TilingContainer) {
        let mru = parent?.mostRecentChild
        let childMru = child.mostRecentChild
        layout = child.layout
        setOrientation(child.orientation)
        for grandchild in child.children {
            let binding = grandchild.unbindFromParent()
            grandchild.bind(to: self, adaptiveWeight: binding.adaptiveWeight, index: INDEX_BIND_LAST)
        }
        child.unbindFromParent()
        childMru?.markAsMostRecentChild()
        if mru != self {
            mru?.markAsMostRecentChild()
        }
    }

    @MainActor func normalizeBinaryTree(rect: Rect) {
        forceBinaryTree()
        setOrientation(rect.width > rect.height ? .h : .v)
        switch children.count {
            case 0: return
            case 1:
                (children[0] as? TilingContainer)?.normalizeBinaryTree(rect: rect)
            default: // 2 — guaranteed by forceBinaryTree
                let rects = rect.sliced(along: orientation, weights: children.map { $0.getWeight(orientation) })
                (children[0] as? TilingContainer)?.normalizeBinaryTree(rect: rects[0])
                (children[1] as? TilingContainer)?.normalizeBinaryTree(rect: rects[1])
        }
    }

    @MainActor private func forceBinaryTree() {
        if children.count <= 2 { return }
        let toWrap = Array(children.dropFirst())
        let wrapper = TilingContainer.newHTiles(parent: self, adaptiveWeight: WEIGHT_AUTO, index: 1)
        for child in toWrap {
            child.unbindFromParent()
            child.bind(to: wrapper, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
        }
    }
}
