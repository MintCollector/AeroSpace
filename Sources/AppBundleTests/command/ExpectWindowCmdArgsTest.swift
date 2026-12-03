@testable import AppBundle
import Common
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
final class ExpectWindowCmdArgsTest {
    @Test func testParseAppIdAndCommands() {
        let args = parseExpectWindow("expect-window --app-id com.x -- 'layout floating' 'exec-and-forget echo hi'")
        assertEquals(args.appId, "com.x")
        assertEquals(args.commands, ["layout floating", "exec-and-forget echo hi"])
        assertEquals(args.timeoutSeconds, nil)
    }

    @Test func testParseTitleRegexAndTimeout() {
        let args = parseExpectWindow(#"expect-window --window-title-regex-substring 'PR #\d+' --timeout 5"#)
        assertEquals(args.windowTitleRegexSubstring?.origin, #"PR #\d+"#)
        assertEquals(args.timeoutSeconds, 5)
        assertEquals(args.takeFocus, false)
    }

    @Test func testParseFocus() {
        let args = parseExpectWindow("expect-window --app-id com.x --focus -- 'move-node-to-workspace 3'")
        assertEquals(args.takeFocus, true)
        assertEquals(args.commands, ["move-node-to-workspace 3"])
    }

    @Test func testZeroCommandsIsValid() {
        let args = parseExpectWindow("expect-window --app-id com.x")
        assertEquals(args.commands, [])
    }

    @Test func testNoConditionsFails() {
        assertEquals(
            parseCommand("expect-window -- 'layout floating'").errorOrNil,
            "At least one of --app-id, --app-name-regex-substring, --window-title-regex-substring is required",
        )
    }

    @Test func testInvalidRegexFails() {
        #expect(parseCommand("expect-window --app-name-regex-substring '('").errorOrNil != nil)
    }
}

private func parseExpectWindow(_ raw: String) -> ExpectWindowCmdArgs {
    (parseCommand(raw).cmdOrDie.singleCmdOrDie as! ExpectWindowCommand).args
}
