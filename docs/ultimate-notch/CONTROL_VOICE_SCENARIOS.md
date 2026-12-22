# Voice replay for macOS Control

Use an unlocked test desktop with Accessibility and Screen Recording. For physical double Escape, also check Input Monitoring. Keep personal windows out of the test. Start with Calculator closed if you want a real second app. The runner can substitute a second disposable fixture. Check `secondaryBundle` before claiming Calculator coverage.

```text
Apple speech file -> Sayso local English transcription -> exact scenario
                                                          |
                                                          v
Test windows <- AX dispatch <- explicit review <- ControlRunEngine
```

This follows Freefall's [speech replay](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/tests/test_voice_e2e.py) approach ([MIT](../../macos/LICENSES.md)). It exercises recorded speech with live windows. Microphone capture, notch hotkeys and cloud planners stay outside this test. The demo planner supplies bounded steps. Audio cannot approve an action.

## Reproduce from repository root

Install Sayso's local English speech model first. [Prepare the fixture](CONTROL_TESTING.md) once. Keep the printed proof directory. The following commands generate test audio without using speakers.

```sh
proof=$(sh macos/Scripts/prepare-control-fixture.sh) || exit 1
speech=$(mktemp -d)
say -v Samantha -r 165 -o "$speech/happy.aiff" "Complete the fixture and calculator sequence."
say -v Samantha -r 165 -o "$speech/deny.aiff" "Deny the final fixture action."
say -v Samantha -r 165 -o "$speech/cancel.aiff" "Cancel the fixture sequence."
say -v Samantha -r 165 -o "$speech/takeover.aiff" "Pause for user takeover."
say -v Samantha -r 165 -o "$speech/double-escape.aiff" "Stop the fixture with double escape."
say -v Samantha -r 165 -o "$speech/app-switch.aiff" "Switch apps during the fixture sequence."
say -v Samantha -r 165 -o "$speech/stale-element.aiff" "Replace the fixture button."
say -v Samantha -r 165 -o "$speech/clarification.aiff" "Clarify the fixture choice."
"$proof/bin/sayso-control-demo" voice "$speech/happy.aiff" "$proof"
```

Use a remote terminal so entering a decision leaves the test app in front. Within 30 seconds of each prompt, approve only the expected step in the owned windows. Type `cancel` on any mismatch. Rerun the final command with each file below. The recognized words select the scenario independently of the filename. Unknown requests stop before opening windows.

| File | Expected result |
|---|---|
| happy.aiff | Five effects, primary fixture finished |
| deny.aiff | Deny final review, four effects |
| cancel.aiff | Cancel before final dispatch, four effects |
| takeover.aiff | Old approval rejected after pause, fresh review completes |
| double-escape.aiff | Cancel after four effects |
| app-switch.aiff | Reject changed foreground app before final dispatch |
| stale-element.aiff | Reject replaced button before final dispatch |
| clarification.aiff | Choose 2, review alternate action, verify alternate result |

For hardware proof run the following command and wait for the physical Escape cue. Press Esc twice within one second on the keyboard. Software events do not count.

```sh
"$proof/bin/sayso-control-demo" voice "$speech/double-escape.aiff" "$proof" --physical-escape
```

Require exit status zero, matching scenario, expected terminal state and effect count in `report.json`. Expect `cancelledDispatchRejected` to be true for cancel and double Escape. For app switch and stale element, expect a failed terminal state with a changed-target message and four effects. Inspect fixture screenshots before sharing. Keep source revision, binary hashes, audio checksums and report together. A scripted Escape run cannot establish hardware input.

To check speech independently, run from the same shell after generating the files. This uses the installed local model and opens no windows.

```sh
(cd macos && SAYSO_FIXTURE_SPEECH="$speech" swift test --filter FixtureVoiceCommandTests)
```
