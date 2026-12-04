@testable import AppBundle
import AppKit
import Common

final class TestWindow: Window, CustomStringConvertible {
    private var _rect: Rect?
    var isMacosFullscreenForTest = false
    var isHiddenInCornerForTest = false
    var onGetAxRect: (@MainActor () -> Void)?
    private var customTitle: String?

    @MainActor
    private init(_ id: OpaqueWindowId, _ app: any AbstractApp, _ parent: NonLeafTreeNodeObject, _ adaptiveWeight: CGFloat, _ rect: Rect?, _ customTitle: String?) {
        _rect = rect ?? Rect(topLeftX: 0, topLeftY: 0, width: 100, height: 100)
        self.customTitle = customTitle
        super.init(id: id, app, lastFloatingSize: nil, parent: parent, adaptiveWeight: adaptiveWeight, index: INDEX_BIND_LAST)
    }

    @discardableResult
    @MainActor
    static func new(
        id: OpaqueWindowId,
        parent: NonLeafTreeNodeObject,
        adaptiveWeight: CGFloat = 1,
        rect: Rect? = nil,
        title: String? = nil,
        app: any AbstractApp = TestApp.shared,
    ) -> TestWindow {
        let wi = TestWindow(id, app, parent, adaptiveWeight, rect, title)
        TestApp.shared._windows.append(wi)
        return wi
    }

    nonisolated var description: String { "TestWindow(\(windowId))" }

    @MainActor
    override func nativeFocus() {
        appForTests = TestApp.shared
        TestApp.shared.focusedWindow = self
    }

    override func closeAxWindow() {
        TabHeaderTitleCache.shared.invalidate(windowId: windowId)
        unbindFromParent()
    }

    override func getTitle(_ cm: CancellationMode) async throws -> String { customTitle ?? description }
    /// Tests key the WindowServer snapshot by the window's own id
    override var nativeWindowId: UInt32? { UInt32(windowId.rawId) }

    func setTitleForTests(_ newTitle: String?) {
        customTitle = newTitle
    }

    @MainActor override func getAxRect(_ cm: CancellationMode) async throws -> Rect? { // todo change to not Optional
        onGetAxRect?()
        onGetAxRect = nil
        return _rect
    }

    @MainActor override func getAxSize(_ cm: CancellationMode) async throws -> CGSize? {
        _rect.map { CGSize(width: $0.width, height: $0.height) }
    }

    override func isMacosFullscreen(_ cm: CancellationMode) async throws -> Bool { isMacosFullscreenForTest }

    override var isHiddenInCorner: Bool { isHiddenInCornerForTest || super.isHiddenInCorner }

    override func setAxFrame(_ topLeft: Point?, _ size: CGSize?) {
        let cur = _rect ?? Rect(topLeftX: 0, topLeftY: 0, width: 0, height: 0)
        _rect = Rect(
            topLeftX: topLeft?.x ?? cur.topLeftX,
            topLeftY: topLeft?.y ?? cur.topLeftY,
            width: size?.width ?? cur.width,
            height: size?.height ?? cur.height,
        )
    }
}

extension OpaqueWindowId: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: UInt64) { self.init(value) }
}
