@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
final class LayoutCmdArgsTest {
    @Test func testParseSticky() {
        let cmd = parseCommand("layout sticky").cmdOrDie.singleCmdOrDie as! LayoutCommand
        assertEquals(cmd.args.toggleBetween.val, [.sticky])
    }

    @Test func testParseStickyAmongOthers() {
        let cmd = parseCommand("layout sticky floating").cmdOrDie.singleCmdOrDie as! LayoutCommand
        assertEquals(cmd.args.toggleBetween.val, [.sticky, .floating])
    }

    @Test func testParseUnknownLayout() {
        switch parseCommand("layout bogus") {
            case .cmd, .help: Issue.record(Comment(rawValue: "Expected failure"))
            case .failure: break
        }
    }
}
