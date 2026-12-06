# AeroSpace — Tiling Window Manager for macOS

Swift codebase. MintCollector/AeroSpace is a fork of nikitabobko/AeroSpace.

## Build

```bash
make check          # swift build --arch arm64
make build-release  # Xcode release build → .release/
make deploy         # build-release, then install: kill, rsync bundle to /Applications, restart
make install        # install the existing .release/ build WITHOUT rebuilding (rsync + restart only)
make upstream-status  # commits behind/ahead upstream/main, and how many files a merge would conflict in
```

The build needs swiftly with the toolchain in `.swift-version` (`swiftly install`). A shell without it
fails with "swiftly is not installed": export `SWIFTLY_HOME_DIR`, `SWIFTLY_BIN_DIR`,
`SWIFTLY_TOOLCHAINS_DIR` and put `~/.swiftly/bin` on `PATH` first.

Tests are swift-testing (`@Suite(.serializedGlobally)`, `@Test`); `assertEquals` records swift-testing
issues, so it doesn't fail an XCTest test. New suites follow the existing ones.

### Syncing upstream

Merge, never rebase (the fork is public). `make upstream-status` shows the size of the next merge; with many
conflicts, merge in stages at upstream commits that keep each conflict set small. Take upstream's names and
structure, then put the fork's behaviour back on top: no aliases for old names. Fork tests that merge cleanly
into a file upstream rewrote can lose `@Test`: check `grep -n '^    func test'` in the test files.

`make deploy` is the one to use after code changes — it rebuilds first. `make install` only copies
the pre-built `.release/`, so it ships stale code unless you ran `build-release` yourself first.

Installing restarts AeroSpace, which re-detects every window on the visible workspace of its
monitor: the windows of every hidden workspace pile onto one, layouts reset, and aero-helper clears
the labels of the emptied Claude session workspaces (`CC<N>`). `make install` wraps the restart in
`script/keep-windows.py save` / `restore`, which puts each window back on its workspace in order,
with each workspace's root layout and monitor, floating windows, aero-helper's workspace labels,
the visible workspaces and focus (nested containers come back flat). It still shuffles the screen for
~15s: ask James before installing. `restore --dry-run` shows what a restore would change; if one
reports something off, `./script/keep-windows.py restore` tries again from the same snapshot.
Tests (fake `aerospace`/`aero-helper`, no AeroSpace needed): `./script/keep-windows-test.py`.

Install uses `rsync --delete` (not `rm -rf` + `cp`) to preserve the directory inode — TCC
invalidates Accessibility grants when the app bundle gets a new inode.

Install copies the app **before** quitting AeroSpace. On 2026-10-14 something relaunched AeroSpace within the
quit-then-copy gap, the old binary kept running, and the new code looked broken. `script/check-running-build.sh`
then fails the install unless the running process is the installed build. It compares the running executable's inode
(`lsof`) with the file's, because `rsync -a` keeps the build's mtime.

### Code signing (stable local identity)

Builds are signed with a **self-signed `AeroSpace Local` identity** (not ad-hoc), giving the app a
stable designated requirement (`identifier "bobko.aerospace" and certificate leaf = <our cert>`).
macOS Accessibility/TCC keys on that requirement, so the grant **persists across rebuilds** — no more
per-deploy re-approval. The cert lives in the login keychain; recreate it (or override the identity)
per the comment in the `Makefile` (`CODESIGN_IDENTITY`). This is "Option A" — for distributing
notarized builds to other Macs you'd swap in a Developer ID cert + notarization (see quanganhdo fork).

## Help text

After editing `docs/aerospace-*.adoc`, regenerate:
```bash
bash script/generate-cmd-help.sh
```

## Key architecture

- Window classification: `Sources/AppBundle/model/AxUiElementWindowType.swift`
  - `isWindowHeuristic()` — real window vs popup
  - `isDialogHeuristic()` — real window vs floating dialog (fullscreen button heuristic + exception list)
- Window detection: `Sources/AppBundle/tree/MacWindow.swift` (`getOrRegister`)
- Window ids: `window-id` is AeroSpace's own (`OpaqueWindowId`), numbered from 1 on every start;
  `window-id-native` is macOS's `CGWindowID`. Each `MacApp` maps them (`windowIdMapping`). A native tab
  group (Finder, Terminal) keeps one `window-id` while its `window-id-native` follows the front tab
  (upstream's tombstones, `nonidempotentNativeTabSwapHeuristic`). aero-helper and keep-windows key
  windows by `window-id-native` so they survive a restart.
- Refresh cycle: `Sources/AppBundle/layout/refresh.swift` (`runHeavyCompleteRefreshSession`)
- Layout normalization: `Sources/AppBundle/normalizeLayoutReason.swift` (includes `validateStillPopups()`)
- Containers: workspace (floating), TilingContainer (tiled), macosPopupWindowsContainer (unmanaged/popups)
- Focus-steal protection (`no-focus` rules): `Sources/AppBundle/focusCache.swift` (`noFocusSuppression` entries;
  bounces in `updateFocusCache` and `fastBounceNoFocusSuppression`). Log: `/tmp/aerospace-focus-cache.log`.
- `expect-window` (fork-only, one-shot scripted window claims): `Sources/AppBundle/windowExpectations.swift`, built on
  the no-focus entries and hooked in three places, in time order:
  app activation (`GlobalObserver`, `bounceExpectedAppActivation`), AX windowCreated (`refresh.swift`,
  `preArmWindowExpectations`), and detection (`runOnWindowDetected(ifConventional:)`, which consumes the expectation and skips config rules).
  Hook detection in `runOnWindowDetected(ifConventional:)`, not `onWindowDetected`: `run-callback` also calls the latter for existing windows.
  User doc: `docs/aerospace-expect-window.adoc`.
- `workspace-back-and-forth` is per monitor (fork-only, `--monitor <monitor-id>|main|secondary|mouse|focused`;
  `workspace --auto-back-and-forth` uses it too): `Sources/AppBundle/monitorWorkspaceHistory.swift` records the workspaces
  each monitor showed, in every refresh session (`checkOnFocusChangedCallbacks_nonCancellable`), skipping dot workspaces
  (`.scratchpad`); `workspace`/`move-node-to-workspace` `next|prev` skip them too (`getNextPrevWorkspace`, unless the
  list comes from stdin). aero-helper has no back-and-forth of its own: ctrl-enter's `aero-helper workspace-back-and-forth`
  reaches this command through `aero-helper run`.
- Mouse-follow suppression (fork-only): `Sources/AppBundle/mouseFollowSuppression.swift`. For 1 s after aero-helper stamps
  `mouse-follow-suppressed-at` in the `com.apple.aerospace` defaults (it does before acting on a click in its UI), `move-mouse`
  run by `on-focus-changed` / `on-focused-monitor-changed` is a no-op (`skipCallbackMoveMouse`, set in
  `checkOnFocusChangedCallbacks_nonCancellable`). Key bindings and the CLI still move the mouse.
- `recheck` rules (fork-only, `recheck = until-matched|every-match|every-change` on an `on-window-detected` rule):
  `Sources/AppBundle/windowRuleRecheck.swift`. Rules run only in the check pass at the end of
  `runHeavyCompleteRefreshSession`; title notifications (`AxWindow.new`, best effort) check in memory and start a
  refresh (at most every 250 ms) only when a rule would fire. Checks match against `Window.lastKnownTitle` through the
  `knownRuleTitle` task-local, never asking the app. User doc: `docs/guide.adoc`, on-window-detected.
- `workspace-sections` (fork-only, `[workspace-sections]`, `move-node-to-section`, `move-node-to-workspace --section`):
  a workspace's root is a row of section containers (`TilingContainer.section`) in config order, each holding windows.
  `Workspace.normalizeSections()` (`Sources/AppBundle/tree/workspaceSections.swift`, first step of `normalizeContainers`)
  keeps it so: whatever lands in the root goes to a section, empty sections go, flattening never removes a section or
  its row. Layout cuts the row by width (`sectionFrames`; collapse or keep an empty slot). Windows keep their section
  across workspaces (`moveWindowToWorkspace`) and when they tile again (`Window.lastSection`). User doc:
  `docs/guide.adoc#sections`.

## Config

- User config: `~/.config/aerospace/aerospace.toml`
- aero-helper profiles: `../aero-helper/profiles.toml`
- **Both files must be updated together** when changing config values (gaps, keybindings, max-window-width, etc.)

## Notable forks (features worth porting)

Full survey (548 forks, ranked + categorized): `~/code/aero-helper/docs/aerospace-fork-survey.md`.
Check upstream PR status before pulling — some may have merged since.

- **`vitorebatista/AeroSpace`** — maintained fork bundling 22 unmerged upstream PRs as `port/<N>-<slug>`
  branches (has `CHANGELOG-FORK`). Easiest cherry-pick source. High-value ports:
  - **#2012** ThreadGuarded-after-destroy RunLoop race crash · **#2098** floating windows after screen wake
  - **#2085** throttle failed app-registration retries · **#2024** floating-rule tiling flash · **#2052** GTK3 black window
  - matching: **#1665** app-id array · **#2082** app-id-regex-substring · **#2081/#2103/#1344** Emacs/Outlook/KeePassXC popups
  - commands: **#1156** resize floating windows · **#1932** `list-windows --sort` · **#2080** `layout --root` · **#1708** `%{all}` var
- **`alexnguyennn/AeroSpace`** — `O(n²)→O(n)` refresh optimization + floating-window data-race fix + startup/config crash fixes.
- **`seatedro/i4`** — architectural: immutable-tree migration, tree-store sync, native macOS tabs, workspace memory.
- **`qubeio/AeroSpace`** — BSP (komorebi-style) auto-layout + `dfs-first`/`dfs-last` focus & swap.
- **`quanganhdo/AeroSpace`** — dwindle layout + **notarized Developer-ID release workflow** (relevant: replaces our
  ad-hoc signing, ends per-deploy Accessibility re-approval).
- **`gavin-ho1/AeroSpace`** — window-sliding animations (AeroSpace ships none). Invasive.
- **`alcibiadesc/AeroSpace`** — QoL: native focused-window border, workspace HUD overlay, new-window anti-flicker.
- **`rafascar/AeroSpace`** — `workspace --view-toggle` (temp merge two workspaces), sticky windows.

Nobody else builds an external state-observer like aero-helper, so nobody else hits our AX-poll stall. Note:
upstream already uses `CGWindowListCopyWindowInfo` in `windowLevelCache.swift` (join by `kCGWindowNumber`) —
extending it to `kCGWindowBounds`/`kCGWindowName` is the stall-proof read-path (see aero-helper `todo.md`).

## PRs

Target `MintCollector/AeroSpace`, not upstream.
