# Testing macOS Control

For spoken multi-app scenarios, see [local voice replay and physical Escape](CONTROL_VOICE_SCENARIOS.md).

Start with the **offscreen check**. It runs the focused Swift tests and prepares two executables. Stop there for routine changes. Run the **live fixture** only in an available macOS GUI session. It brings a window to the front.

## What the rig tests

```text
Terminal decision ──────────────┐
                               ▼
Scripted planner ──▶ ControlRunEngine ──▶ AXDesktopController
                           ▲                       │
                           │                       ▼
                           └──── fresh AX state ◀── Control Fixture
```

[The runner](../../macos/Sources/SaysoControlDemoRunner/SaysoControlDemoRunner.swift) starts one [SwiftUI fixture](../../macos/Sources/SaysoControlFixture/SaysoControlFixtureApp.swift) and binds capture to its process ID and the window title `Control Fixture`. The window says **Offline Control Fixture**. Its only button changes an in-memory label from `Result: ready` to `Result: completed`. It is a separate executable from Sayso Notch.

[The scripted planner](../../macos/Sources/SaysoControlDemo/FixtureDemoPlanner.swift) asks for a reviewed press of **Complete fixture task**. It reports completion only after seeing the changed label through Accessibility (AX). No model service, account, microphone or installed Sayso app is needed for this task. SwiftPM may download build dependencies on first use.

| Check | Evidence it gives |
|---|---|
| `DesktopControlSettingTests` | Desktop Control defaults off and both choices persist in isolated settings. |
| `JevCycleConfidenceTests`, `ControlAXMessagingTests` | Invalid confidence and ambiguous AX write results fail safely. |
| `ControlRunEngineTests` | Synthetic flows exercise clarification, stale approvals, cancellation, duplicate actions and uncertain writes. |
| `FixtureDemoPlannerTests`, `FixtureEngineTests` | Fake snapshots cover the review requirement, wrong ID, denial, one approved execution and observable completion. |
| `FixtureApplicationTests` | Each run gets its own app bundle. A different process, executable or bundle cannot stand in for the reviewed target. |
| Live fixture | Separate processes, a real window, real AX dispatch and a visible result. |

## 1. Offscreen check

Use local-mac, macOS 14 or later, with Xcode and Swift 6. Run from a clean checkout at the revision you are testing. If several worktrees share a Mac, use the same **absolute** `SAYSO_CONTROL_BUILD_ROOT` for all of them. When a lead has supplied a shared build directory and lock, set it to the directory **containing** `build/` and `swift.lock`. Otherwise the default is `~/Library/Caches/sayso-control`.

Run in one Terminal session from the repository root. Switching worktrees can cause SwiftPM to recompile even with a shared cache.

```sh
git status --short
git rev-parse HEAD
proof=$(macos/Scripts/prepare-control-fixture.sh) &&
  test -n "$proof" &&
  shasum -a 256 -c "$proof/binaries.sha256" &&
  printf 'Ready for optional live checks in %s\n' "$proof"
```

[The preparation script](../../macos/Scripts/prepare-control-fixture.sh) waits up to 20 minutes for the exclusive build lock shared across worktrees. It checks for at least 15 GiB free before each SwiftPM operation and limits SwiftPM to three jobs. It checks the build paths, copies both executables into a fresh directory and verifies their signatures. Holding the lock through the copy keeps another build from replacing either binary. Run the script directly, outside any other build lock.

**Pass** requires the final ready message, both binaries marked `OK`, a passing Swift Testing summary and passes for all three named fixture tests below. An XCTest summary with zero tests can precede Swift Testing. Check the actual results.

```sh
cat "$proof/head.txt" "$proof/status.txt" "$proof/host.txt"
grep -E 'approvalExecutesOnceAndObservesResult|denialDoesNotExecute|bindsOnlyLiveExpectedPIDAndApplicationPaths|Test run with' "$proof/tests.log"
```

On failure, stop. The script prints its evidence directory to stderr before testing. Inspect the log there. A dirty `status.txt` means the checkout contained local changes. Record them or repeat on a clean revision before reporting evidence for that commit. The directory is temporary. Save sanitized results and fixture-only images with the PR before ending the session.

## 2. Live fixture (visible, opt in)

Reserve the desktop first. Use a disposable session with Accessibility and screen capture permissions already available to the test host. If someone is working on the desktop or permissions are missing, record the live step as **blocked**. Leave system permissions and personal apps alone.

Keep the same shell and `proof` from step 1. Check for an earlier run using `ps -axo pid,ppid,etime,comm | grep -E '/(SaysoControlFixture|sayso-control-demo)$'`. Expect no matches. If one exists, identify its owner before continuing.

**Deny first.** The following command opens a window. At the Terminal prompt type exactly `deny` and press Return. Leave the fixture button alone.

```sh
test -n "$proof" && mkdir "$proof/deny" &&
  "$proof/bin/sayso-control-demo" "$proof/deny"
```

**Approve second.** Check that the first fixture exited. Start a fresh instance below. Type exactly `approve` at the Terminal prompt and press Return. The runner must perform the press.

```sh
test -n "$proof" && mkdir "$proof/approve" &&
  "$proof/bin/sayso-control-demo" "$proof/approve"
```

| Run | Expected terminal output | Before and after images |
|---|---|---|
| Deny | `Denied. Result: ready` | `deny/before.png` and `deny/after-deny.png` both show ready. |
| Approve | `Approved. Result: completed` | `approve/before.png` shows ready. `approve/after-approve.png` shows completed. |

Require exit status zero on each run, the expected terminal output, and the correct labels in the four window captures. Inspect the images before sharing. Focus or window shadows can change pixels without changing the label. Record hashes with `shasum -a 256 "$proof"/deny/*.png "$proof"/approve/*.png`. Compare with the [reference captures](../../macos/ControlFixture/screenshots/). Repeat the process check after both runs.

## 3. Packaged-app modes and takeover (visible, opt in)

Use the packaged Sayso app from the revision under test in a reserved, disposable macOS session. Use only fixture content and a test account. Before starting, check **System Settings → Privacy & Security → Input Monitoring** for the packaged app. In a disposable session where permission is missing, verify a Control command stops at the Input Monitoring prompt before planning or dispatch. Grant access only in the disposable session and reopen Sayso if the listener cannot start.

With Desktop Control enabled, select **Drive** and start a command against the test fixture that produces a reviewed action. Leave the review open. Press physical **Esc** once. The run should pause and dismiss the pending review. Choose **Resume**, then verify a fresh review appears and the fixture remains unchanged until you approve the new review. In a separate run, press physical **Esc** twice within one second. The run should cancel, clear the pending review and leave the fixture unchanged. Use two separate presses and release the key between them.

The single-button demo uses Drive with its own review prompt. The multi-app physical Escape scenario in section 7 runs the production input monitor inside the standalone runner. Record the packaged-app exercise separately from the standalone fixture.

## 4. Failure handling

| Symptom | Action |
|---|---|
| No matching tests, missing runner, wrong worktree | Verify the checkout includes [#166](https://github.com/stevengonsalvez/sayso/pull/166). Confirm the SwiftPM source paths and rerun preparation from the intended checkout. |
| Low disk or lock timeout | Stop new builds. Report available space or the current build owner. Leave other worktrees, locks and caches intact. |
| Missing Accessibility, blank image or screenshot failure | Record the failed step and permission state. Use an already authorized test session. Never substitute a full desktop capture. |
| `Unavailable: Activate SaysoControlFixture`, stale target or extra window | Stop. The reviewed target could not be verified. Record the process IDs, executable paths and output. Never click manually, replay the approval or relax the target check. |
| Window remains after exit | Check its process path against the unique `Fixture-*.app/Contents/MacOS/SaysoControlFixture` under this run's `deny/` or `approve/` directory. Quit only a verified fixture you started, using normal Quit. Leave unrelated apps and Terminal sessions alone. |
| Screenshot already exists | Use a new evidence directory from step 1. Preserve the failed run. |

## 5. Match the test to the change

The preparation script runs the foundation suites only. For a feature change, find its tests at the revision under review. Some suites land in later [#157](https://github.com/stevengonsalvez/sayso/issues/157) slices. A missing suite is a coverage gap. Check the branch before interpreting a zero-test result.

```sh
git ls-files 'macos/Tests/*/*Control*Tests.swift' 'macos/Tests/*/Fixture*Tests.swift'
git grep -n 'func instantCommandsBypassModelAndComplete' -- macos/Tests
```

| Change | Look for | What to verify |
|---|---|---|
| Planner or streaming | `ControlModelPlannerTests`, `ControlRunEngineStreamTests` | Use recorded responses. First command runs before EOF. Invalid lines, cancellation and transport errors stop without replay. |
| Safety or takeover | `ControlSafetyTests`, `ControlInputMonitorTests` | Denied actions leave no side effect. Double Escape stops the run. User input pauses it and stale approvals cannot resume it. |
| Modes or instant commands | `ControlExecutionModeTests`, `ControlRunEngineTests` | Dry-run and Guide do not dispatch. Background leaves the pointer still. Instant commands make zero planner calls. |
| Vision or actions | `ControlPerceptionTests`, `ControlActionRoutingTests` | Private mode blocks export. Changed pixels or targets invalidate review. Check actual window state after a drag. An event count alone cannot prove delivery. |
| Local protocol or MCP | `ControlInteropStdioTests`, `ControlInteropReviewTests` | Use a disposable socket. Check observe, act and run_task for both allowed and rejected requests. Consent to start a task does not approve a click. |
| Live voice | `ControlLiveVoicePreviewTests`, `ControlRealtimeSessionTests` | Use a fake socket. Flag off or missing consent prevents startup. Stop must reject late audio and tool calls. |

Check the matching test names and outcomes in the native CI log for the same commit. Record any live behavior separately. Render tests can verify layout, but a screenshot of a button cannot prove that pressing it works.

### Offscreen before-and-after renders

The macOS CI run creates a fresh directory under the runner's temporary directory and passes its path to the native tests as `SAYSO_CONTROL_RENDER_DIR`. `ControlPerceptionRenderTests` renders Control Status before Window Preview and after adding it, using a synthetic checklist. It draws the views offscreen without capturing the desktop or a user app.

Open **Actions**, select the macOS run for the exact PR head, and download **control-offscreen-renders** under **Artifacts**. The artifact contains `control-perception-before.png` and `control-perception-after.png` and expires after three days. With an existing local output directory, the same test accepts `SAYSO_CONTROL_RENDER_DIR` or the legacy `SAYSO_PERCEPTION_PNG_DIR`.

## 6. Report what ran

Record the commit, dirty state, macOS and Swift versions, suite names and counts, exact decisions, observed labels, exit statuses and sanitized evidence links. Mark skipped, failed and blocked checks explicitly. Preserve the first failure even if a rerun passes. For [#157](https://github.com/stevengonsalvez/sayso/issues/157), link the merged PR and named proof in the [parity matrix](https://github.com/stevengonsalvez/sayso/issues/157#issuecomment-7748852083). Keep routine worker updates in one worktree comment.

The standalone fixture provides isolated Control engine evidence. Packaged-app behavior, provider accuracy, live microphone input, packaged-app takeover, vision, MCP and drag delivery need separate checks. For the UI switch use [DesktopControlSettingUITests](../../macos/UITests/DesktopControlSettingUITests.swift) in an isolated test account. For installed-app flows see [E2E batch 1, section 6](E2E_BATCH_1.md). The [macOS CI workflow](../../.github/workflows/macos.yml) runs the full package tests with a disposable Keychain and validates the packaged app. Report CI separately from live results.

## 7. Multi-app scenarios

On a reserved test desktop with Accessibility and screen capture permissions, run one scenario from the repository root.

```sh
printf '%s\n' approve approve approve approve approve |
  macos/Scripts/run-control-scenario.sh happy
```

With the matched executables already built, run `"$proof/bin/sayso-control-demo" scenario happy "$proof"` and supply decisions on stdin. Prompts go to stderr. Enter each exact answer within 30 seconds. Each approval applies to the pending step. Denial, cancellation, and closed stdin stop the run. Use a pipe or a terminal on a separate device so replying does not change the test desktop's foreground app.

The production Control engine stages the first fixture, switches to a second app, presses a button there, and returns to the first fixture before any interruption. The runner tries a fresh Calculator showing zero with a visible 7 key. It falls back to a second disposable fixture when Calculator is already running or the fresh Calculator fails its preflight. Only the two owned processes can receive actions. Each path checks fresh AX state and foreground identity independently of action delivery. The run directory contains primary-fixture before and after images and a JSON report with observed effects, dispatch count, terminal outcome, and elapsed milliseconds. The same successful report is printed to stdout.

| Scenario | Expected evidence |
|---|---|
| `happy` | Five dispatches. Final fixture shows finished. |
| `deny` | Deny the final review. Four dispatches. Fixture stays staged. |
| `cancel` | Approve the final review. The production executor rejects the cancelled dispatch at entry. |
| `takeover` | Enter `takeover`. Old approval fails before and after resume. Fresh review can finish. |
| `double-escape` | Approve the final review, then enter `escape escape` to deliver scripted pause and emergency cancellation. Four dispatches. |
| `app-switch` | The second owned app takes focus before final approval. Old target is rejected. |
| `stale-element` | The fixture replaces the reviewed control before approval. Old element is rejected. |
| `clarification` | Enter `2` and approve the new review. Only the alternate effect occurs. |

For physical Escape evidence run the command below with Input Monitoring enabled.

```sh
printf '%s\n' approve approve approve approve approve |
  macos/Scripts/run-control-scenario.sh double-escape --physical-escape
```

When the fixture shows **Press Esc twice now**, press Esc twice within one second. The approved action is preparing and the cue expires after 90 seconds. The production input monitor confirms the pair. The packaged-app proof for #149 remains a separate run.

For CI and offscreen regression tests, run `cd macos && swift test --filter ControlScenarioTests`. The macOS workflow already includes the suite in its full package test step. The suite uses the production engine with a simulated desktop, independently verifies effects and terminal states, and passes offscreen key samples through the production Escape classifier. Live AX, real hardware, and voice each require their own evidence.

The test process draws on Freefall's scripted-provider and live verification approach, credited under MIT. See the [Freefall notice](../../macos/LICENSES.md).
