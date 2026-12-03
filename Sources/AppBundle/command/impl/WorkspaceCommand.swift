import AppKit
import Common
import Foundation

struct WorkspaceCommand: Command {
    let args: WorkspaceCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode { // todo refactor
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        let focusedWs = target.workspace

        // Dissolve any active view-toggles before switching workspaces.
        // (skip if this IS a view-toggle command — it manages its own state)
        if !args.viewToggle {
            dissolveViewToggles(workspace: focusedWs)
        }

        let workspaceName: String
        switch args.target.val {
            case .relative(let nextPrev):
                let workspaceResult = getNextPrevWorkspace(
                    current: focusedWs,
                    isNext: nextPrev == .next,
                    wrapAround: args.wrapAround,
                    stdin: args.useStdin ? io.readStdin() : nil,
                    target: target,
                )
                switch workspaceResult {
                    case .success(let ws): workspaceName = ws.name
                    case .failure(let err): return .fail(io.err(err))
                }
            case .direct(let name):
                workspaceName = name.raw
                if args.viewToggle {
                    if focusedWs.name == workspaceName {
                        return .succ // Noop: can't view-toggle your own workspace
                    }
                    // Toggling off still works: it puts back what toggling on moved
                    let isToggledOn = focusedWs.viewToggledStates.contains { $0.donorWorkspaceName == workspaceName }
                    if !isToggledOn && (focusedWs.sections != nil || config.workspaceSections?.applies(to: workspaceName) == true) {
                        return .fail(io.err("workspace --view-toggle doesn't work with workspace-sections yet"))
                    }
                    performViewToggle(hostWorkspace: focusedWs, donorWorkspaceName: workspaceName)
                    return .succ
                }
                if args.autoBackAndForth && focusedWs.name == workspaceName {
                    return WorkspaceBackAndForthCommand(args: WorkspaceBackAndForthCmdArgs(rawArgs: [])).run(env, io)
                }
        }
        if focusedWs.name == workspaceName {
            return switch args.failIfNoop {
                case true: .fail
                case false:
                    .succ(io.err("Workspace '\(workspaceName)' is already focused. Tip: use --fail-if-noop to exit with non-zero code"))
            }
        } else {
            return .from(bool: Workspace.get(byName: workspaceName).focusWorkspace())
        }
    }
}

@MainActor func getNextPrevWorkspace(current: Workspace, isNext: Bool, wrapAround: Bool, stdin: String?, target: LiveFocus) -> ResOrStr<Workspace> {
    Result { () throws(String) in
        let stdinWorkspaces: [WorkspaceName] = try stdin?.split(whereSeparator: \.isWhitespace)
            .map { String($0).trim() }
            .filter { !$0.isEmpty }
            .mapAllOrFailure(WorkspaceName.parse)
            .get()
            ?? []
        let currentMonitor = current.workspaceMonitorInfo
        // Dot workspaces (.scratchpad, .slack) hold stashed windows: never a stop on the way, only a place to
        // leave. A list from stdin is followed as given
        let workspaces: [Workspace] = stdin != nil
            ? stdinWorkspaces.map { Workspace.get(byName: $0.raw) }
            : Workspace.all.filter { $0.workspaceMonitorInfo.rect.topLeftCorner == currentMonitor.rect.topLeftCorner }
                .filter { !$0.name.starts(with: ".") }
                .toSet()
                .union([current])
                .sorted()
        if workspaces.isEmpty { throw "The list of workspaces is empty" }
        let index = workspaces.firstIndex(where: { $0 == target.workspace })
            .map { index in isNext ? index + 1 : index - 1 }
            ?? 0
        return wrapAround
            ? try workspaces.get(wrappingIndex: index).toResult("List of workspaces is empty").get()
            : try workspaces.getOrNil(atIndex: index)
                .toResult(
                    index >= workspaces.count
                        ? "Reached the end of the supplied workspaces list"
                        : "Reached the beginning of the supplied workspaces list",
                )
                .get()
    }
}
