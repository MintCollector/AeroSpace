@testable import AppBundle
import Testing

@Suite struct PositionOnlyWriteTest {
    let hidden = PositionOnlyWrite(asked: Point(x: 2559, y: 1439), landed: Point(x: 2559, y: 1408))

    @Test func testSkipsAskingForTheSameCornerAgain() {
        #expect(hidden.matches(asked: Point(x: 2559, y: 1439), current: Rect(topLeftX: 2559, topLeftY: 1408, width: 800, height: 600)))
    }

    @Test func testWritesWhenTheWindowWasMoved() {
        #expect(!hidden.matches(asked: Point(x: 2559, y: 1439), current: Rect(topLeftX: 300, topLeftY: 40, width: 800, height: 600)))
    }

    @Test func testWritesWhenAskedForAnotherSpot() {
        #expect(!hidden.matches(asked: Point(x: 5119, y: 1439), current: Rect(topLeftX: 2559, topLeftY: 1408, width: 800, height: 600)))
    }

    @Test func testWritesWhenTheFrameCantBeRead() {
        #expect(!hidden.matches(asked: Point(x: 2559, y: 1439), current: nil))
    }
}
