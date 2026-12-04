import Common
import Foundation

struct WindowWithPrefetchedTitle {
    let window: Window
    let title: String?
    let rect: Rect?

    private init(window: Window, title: String?, rect: Rect?) {
        self.window = window
        self.title = title
        self.rect = rect
    }

    static func resolveWindow(_ window: Window, for formatVar: FormatVar) async throws -> Self {
        try await resolveWindow(
            window,
            needsTitle: formatVar == .window(.windowTitle),
            needsRect: [.window(.windowX), .window(.windowY), .window(.windowWidth), .window(.windowHeight)].contains(formatVar),
        )
    }

    private static let rectVarNames: Set<String> = [
        FormatVar.WindowFormatVar.windowX.rawValue,
        FormatVar.WindowFormatVar.windowY.rawValue,
        FormatVar.WindowFormatVar.windowWidth.rawValue,
        FormatVar.WindowFormatVar.windowHeight.rawValue,
    ]

    static func resolveWindow(_ window: Window, for format: [StringInterToken], _ cm: CancellationMode = .cancellable) async throws -> Self {
        var needsTitle = false
        var needsRect = false
        for token in format {
            if case .interVar(let v) = token {
                if v.rawValue == FormatVar.WindowFormatVar.windowTitle.rawValue { needsTitle = true }
                if rectVarNames.contains(v.rawValue) { needsRect = true }
            }
        }
        return try await resolveWindow(window, needsTitle: needsTitle, needsRect: needsRect, cm)
    }

    static func resolveWindow(_ window: Window, needsTitle: Bool, needsRect: Bool, _ cm: CancellationMode = .cancellable) async throws -> Self {
        let title: String? = needsTitle ? try await window.titleForRules(cm) : nil
        let rect: Rect? = needsRect ? try await resolveRect(window, cm) : nil
        return .init(window: window, title: title, rect: rect)
    }

    /// Resolve title + rect from a pre-read WindowServer snapshot (one `CGWindowListCopyWindowInfo`
    /// for the whole tree), touching AX only as a fallback. Used by `list-tree` so the read path
    /// makes no per-window AX call when the snapshot already has the data.
    /// - title: snapshot title (Screen Recording granted) → else AX `window.title`.
    /// - rect: cached `lastAppliedLayoutPhysicalRect` (logical; correct for tiled windows incl.
    ///   ones on hidden workspaces parked off-screen) → else snapshot bounds → else AX `getAxRect()`.
    @MainActor static func resolveWindow(_ window: Window, fromSnapshot snap: [UInt32: CgWindowInfo]) async throws -> Self {
        let info = snap[window: window]
        let title: String? = if let snapTitle = info?.title { snapTitle } else { try await window.getTitle(.cancellable) }
        let rect: Rect? = if let cached = window.lastAppliedLayoutPhysicalRect {
            cached
        } else if let snapRect = info?.rect {
            snapRect
        } else {
            try await window.getAxRect(.cancellable)
        }
        return .init(window: window, title: title, rect: rect)
    }

    /// Prefer the rect AeroSpace already computed during layout (held in memory) over a
    /// cross-process AX query. Tiled, non-fullscreen windows always have
    /// `lastAppliedLayoutPhysicalRect` set, and it equals what was pushed to AX via
    /// `setAxFrame` (see layoutRecursive). Floating/fullscreen windows have a nil cache and
    /// fall back to the live AX rect. This is the single rect source for list-windows and
    /// list-tree; it eliminates the per-poll AX rect walk that stalls the serialized MainActor.
    static func resolveRect(_ window: Window, _ cm: CancellationMode = .cancellable) async throws -> Rect? {
        if let cached = window.lastAppliedLayoutPhysicalRect { return cached }
        return try await window.getAxRect(cm)
    }

    /// A window whose title (and rect) the caller already has
    static func prefetched(window: Window, title: String?, rect: Rect? = nil) -> Self {
        .init(window: window, title: title, rect: rect)
    }
}

enum AeroObj {
    case window(WindowWithPrefetchedTitle)
    case workspace(Workspace)
    case app(any AbstractApp)
    case monitor(MonitorInfo)

    var kind: AeroObjKind {
        switch self {
            case .window: .window
            case .workspace: .workspace
            case .app: .app
            case .monitor: .monitor
        }
    }
}

extension [AeroObj] {
    @MainActor
    func format(_ format: [InterToken<InterVar>]) -> Result<[String], [InterVarExpansionError]> {
        var cellTable: [[Cell<String>]] = []
        for obj in self {
            var line: [Cell<String>] = []
            var curCell: String = ""
            var errors = [InterVarExpansionError]()
            for token in format {
                switch token {
                    case .interVar(.plainInterVar(.rightPadding)):
                        line.append(Cell(value: curCell, rightPadding: true))
                        curCell = ""
                    case .literal(let literal):
                        curCell += literal
                    case .interVar(let value):
                        switch value.expandFormatVar(obj: obj) {
                            case .success(let expanded): curCell += expanded.toString()
                            case .failure(let error): errors.append(error)
                        }
                }
            }
            if !errors.isEmpty { return .failure(errors) }
            line.append(Cell(value: curCell, rightPadding: false))
            cellTable.append(line)
        }
        let result = cellTable
            .transposed()
            .map { column in
                let columndWidth = column.lazy.map { $0.value.count }.max().orDie()
                return column.map {
                    $0.rightPadding
                        ? $0.value + String(repeating: " ", count: columndWidth - $0.value.count)
                        : $0.value
                }
            }
            .transposed()
            .map { line in line.joined(separator: "") }
        return .success(result)
    }
}

enum Primitive: Encodable {
    case bool(Bool)
    case int(Int64)
    case string(String)

    enum Kind: String {
        case bool = "Bool"
        case int = "Int"
        case string = "String"
    }

    var kind: Kind {
        switch self {
            case .bool: .bool
            case .int: .int
            case .string: .string
        }
    }

    func toString() -> String {
        switch self {
            case .bool(let x): x.description
            case .int(let x): x.description
            case .string(let x): x
        }
    }

    func encode(to encoder: any Encoder) throws {
        let value: Encodable = switch self {
            case .bool(let x): x
            case .int(let x): x
            case .string(let x): x
        }
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    public static func int(_ int: UInt32) -> Self { .int(Int64(exactly: int).orDie()) }
    public static func int(_ int: UInt64) -> Self { .int(Int64(exactly: int).orDie()) }
    public static func int(_ int: Int32) -> Self { .int(Int64(exactly: int).orDie()) }
    public static func int(_ int: Int) -> Self { .int(Int64(exactly: int).orDie()) }
}

private struct Cell<T> {
    let value: T
    let rightPadding: Bool
}

extension FormatVar {
    @MainActor func expandFormatVar(obj: AeroObj) -> Result<Primitive, InterVarExpansionError> {
        switch (obj, self) {
            case (.window(let w), .workspace):
                return w.window.nodeWorkspace.flatMap(AeroObj.workspace).map(expandFormatVar) ?? .success(.string("NULL-WORKSPACE"))
            case (.window(let w), .monitor):
                return w.window.nodeMonitorInfo.flatMap(AeroObj.monitor).map(expandFormatVar) ?? .success(.string("NULL-MONITOR"))
            case (.window(let w), .app):
                return expandFormatVar(obj: .app(w.window.app))
            case (.window(_), .window): break

            case (.workspace(let ws), .monitor):
                return expandFormatVar(obj: AeroObj.monitor(ws.workspaceMonitorInfo))
            case (.workspace, _): break

            case (.app(_), _): break
            case (.monitor(_), _): break
        }

        switch (obj, self) {
            case (.window(let w), .window(let f)):
                return switch f {
                    case .windowId: .success(.int(w.window.windowId.rawId))
                    case .windowIdNative: .success(w.window.nativeWindowId.map(Primitive.int) ?? .string("NULL-WINDOW-ID"))
                    case .windowIsFullscreen: .success(.bool(w.window.isFullscreen))
                    case .windowTitle: .success(.string(w.title.orDie("Title wasn't prefetched")))
                    case .windowLayout, .windowParentContainerLayout: toLayoutResult(w: w.window)
                    case .windowParentContainerOrientation: toOrientationResult(w: w.window)
                    case .windowX: .success(.int(w.rect.map { Int($0.topLeftX) } ?? 0))
                    case .windowY: .success(.int(w.rect.map { Int($0.topLeftY) } ?? 0))
                    case .windowWidth: .success(.int(w.rect.map { Int($0.width) } ?? 0))
                    case .windowHeight: .success(.int(w.rect.map { Int($0.height) } ?? 0))
                    case .windowTreeIndex: .success(.int(w.window.ownIndex(in: .all) ?? 0))
                    case .windowSection: .success(.string(w.window.sectionName ?? ""))
                }
            case (.workspace(let w), .workspace(let f)):
                return switch f {
                    case .workspaceName: .success(.string(w.name))
                    case .workspaceVisible: .success(.bool(w.isVisible))
                    case .workspaceFocused: .success(.bool(globalFocus.workspace == w))
                    case .workspaceRootContainerLayout:
                        // workspace-sections: the sections' layout, in the default section's orientation
                        .success(.string(w.sections == nil
                                ? toLayoutString(tc: w.rootTilingContainer)
                                : toLayoutString(w.sectionsLayout, w.rootLayoutContainer.orientation)))
                    case .workspaceRootContainerOrientation: .success(.string(toOrientationString(w.rootLayoutContainer.orientation)))
                }
            case (.monitor(let m), .monitor(let f)):
                return switch f {
                    case .monitorId_oneBased: .success(m.monitorId_oneBased.map { .int($0) } ?? .string("NULL-MONITOR-ID"))
                    case .monitorAppKitNsScreenScreensId: .success(.int(m.monitorAppKitNsScreenScreensId))
                    case .monitorName: .success(.string(m.name))
                    case .monitorIsMain: .success(.bool(m.isMain))
                    case .monitorWidth: .success(.int(Int(m.width)))
                    case .monitorHeight: .success(.int(Int(m.height)))
                }
            case (.app(let a), .app(let f)):
                return switch f {
                    case .appBundleId: .success(.string(a.rawAppBundleId ?? "NULL-APP-BUNDLE-ID"))
                    case .appName: .success(.string(a.name ?? "NULL-APP-NAME"))
                    case .appPid: .success(.int(a.pid))
                    case .appExecPath: .success(.string(a.execPath ?? "NULL-APP-EXEC-PATH"))
                    case .appBundlePath: .success(.string(a.bundlePath ?? "NULL-APP-BUNDLE-PATH"))
                }
            default: break
        }
        return .failure(.unknownInterpolationVariable(unknownInterpolationVariable(variable: rawValue, obj)))
    }
}

enum InterVarExpansionError: LocalizedError, CustomStringConvertible {
    case unknownInterpolationVariable(String)
    case nullParent(String)
    case notPossible(String)
    case windowParentIllegalRelation(String)
    case rightPaddingCannotBeExpanded(String)

    public var description: String {
        switch self {
            case .unknownInterpolationVariable(let msg): msg
            case .nullParent(let msg): msg
            case .notPossible(let msg): msg
            case .windowParentIllegalRelation(let msg): msg
            case .rightPaddingCannotBeExpanded(let msg): msg
        }
    }

    public var errorDescription: String? { description }
}

extension PlainInterVar {
    @MainActor func expandFormatVar() -> Result<Primitive, InterVarExpansionError> {
        switch self {
            case .newline: .success(.string("\n"))
            case .tab: .success(.string("\t"))
            case .rightPadding:
                .failure(.rightPaddingCannotBeExpanded("\(PlainInterVar.rightPadding.rawValue.singleQuoted) interpolation variable cannot be expanded"))
            case .all:
                .failure(.rightPaddingCannotBeExpanded("\(PlainInterVar.all.rawValue.singleQuoted) interpolation variable cannot be expanded"))
        }
    }
}

extension InterVar {
    @MainActor func expandFormatVar(obj: AeroObj) -> Result<Primitive, InterVarExpansionError> {
        switch self {
            case .formatVar(let it): it.expandFormatVar(obj: obj)
            case .plainInterVar(let it): it.expandFormatVar()
        }
    }
}

func unknownInterpolationVariable(variable: String, _ obj: AeroObj) -> String {
    "Unknown interpolation variable '\(variable)'. " +
        "Possible values:\n\(getAvailableInterVars(for: obj.kind).joined(separator: "\n").prependLines("  "))"
}

private func toOrientationString(_ orientation: Orientation) -> String {
    switch orientation {
        case .h: return "horizontal"
        case .v: return "vertical"
    }
}

private func toLayoutString(tc: TilingContainer) -> String { toLayoutString(tc.layout, tc.orientation) }

private func toLayoutString(_ layout: Layout, _ orientation: Orientation) -> String {
    switch (layout, orientation) {
        case (.tiles, .h): return LayoutCmdArgs.LayoutDescription.h_tiles.rawValue
        case (.tiles, .v): return LayoutCmdArgs.LayoutDescription.v_tiles.rawValue
        case (.accordion, .h): return LayoutCmdArgs.LayoutDescription.h_accordion.rawValue
        case (.accordion, .v): return LayoutCmdArgs.LayoutDescription.v_accordion.rawValue
        case (.scrolling, _): return LayoutCmdArgs.LayoutDescription.scrolling.rawValue
        case (.tabs, _): return LayoutCmdArgs.LayoutDescription.tabs.rawValue
    }
}

private func toLayoutResult(w: Window) -> Result<Primitive, InterVarExpansionError> {
    guard let parent = w.parent else { return .failure(.nullParent("NULL-PARENT")) }
    return switch getChildParentRelation(child: w, parent: parent) {
        case .tiling(let tc):
            {
                let rootContainer = w.parentsWithSelf.compactMap { $0 as? TilingContainer }.last
                let layoutContainer = rootContainer?.layout == .scrolling ? rootContainer ?? tc : tc
                return .success(.string(toLayoutString(tc: layoutContainer)))
            }()
        case .floatingWindow: .success(.string(LayoutCmdArgs.LayoutDescription.floating.rawValue))
        case .macosNativeFullscreenWindow: .success(.string("macos_native_fullscreen"))
        case .macosNativeHiddenAppWindow: .success(.string("macos_native_window_of_hidden_app"))
        case .macosNativeMinimizedWindow: .success(.string("macos_native_minimized"))
        case .macosPopupWindow: .success(.string("NULL-WINDOW-LAYOUT"))

        case .rootTilingContainer: .failure(.notPossible("Not possible"))
        case .shimContainerRelation: .failure(.windowParentIllegalRelation("Window cannot have a shim container relation"))
    }
}

private func toOrientationResult(w: Window) -> Result<Primitive, InterVarExpansionError> {
    guard let parent = w.parent else { return .failure(.nullParent("NULL-PARENT")) }
    return switch getChildParentRelation(child: w, parent: parent) {
        case .tiling(let tc): .success(.string(toOrientationString(tc.orientation)))
        case .floatingWindow: .success(.string("NULL-ORIENTATION"))
        case .macosNativeFullscreenWindow: .success(.string("NULL-ORIENTATION"))
        case .macosNativeHiddenAppWindow: .success(.string("NULL-ORIENTATION"))
        case .macosNativeMinimizedWindow: .success(.string("NULL-ORIENTATION"))
        case .macosPopupWindow: .success(.string("NULL-ORIENTATION"))

        case .rootTilingContainer: .failure(.notPossible("Not possible"))
        case .shimContainerRelation: .failure(.windowParentIllegalRelation("Window cannot have a shim container relation"))
    }
}
