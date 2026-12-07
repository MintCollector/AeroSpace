import AppKit

/// Fork: macOS keeps part of every window on screen, so a window hidden in a monitor's corner lands a few points
/// away from where it was asked to go (2559,1439 lands at 2559,1408). The "already there" check never matched, so
/// every refresh re-hid every hidden window: 87% of all frame writes. This remembers where a position-only write
/// (what hiding does) landed, so the same request can be skipped while the window hasn't moved since
struct PositionOnlyWrite: Equatable {
    let asked: Point
    let landed: Point

    /// The window still sits where the same request put it last time: asking again would change nothing
    func matches(asked newAsk: Point, current: Rect?) -> Bool {
        guard let current else { return false }
        return isClose(asked, newAsk) && isClose(landed, Point(x: current.topLeftX, y: current.topLeftY))
    }

    private func isClose(_ a: Point, _ b: Point) -> Bool { abs(a.x - b.x) < 1 && abs(a.y - b.y) < 1 }
}
