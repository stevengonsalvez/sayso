# Voice replay for macOS Control

Use an unlocked test desktop with Accessibility and Screen Recording. For physical double Escape, also check Input Monitoring. Keep personal windows out of the test. Start with Calculator closed if you want a real second app. The runner can substitute a second disposable fixture. Check `secondaryBundle` before claiming Calculator coverage.

```text
Apple speech file -> on-device English transcription -> exact scenario
                                                          |
                                                          v
Test windows <- AX dispatch <- explicit review <- ControlRunEngine
```

This follows Freefall's [speech replay](https://github.com/walidboulanouar/freefall/blob/67d375713405aab12cea4bc5eadab121d822af71/tests/test_voice_e2e.py) approach ([MIT](../../macos/LICENSES.md)). It exercises recorded speech with live windows. Microphone capture, notch hotkeys and cloud planners stay outside this test. The demo planner supplies bounded steps. Audio cannot approve an action.

## Reproduce from repository root

Use a remote terminal connected to the unlocked test Mac. Install Sayso's local English model for a repeatable baseline. Sayso's local route can also use authorized Apple on-device speech recognition. A pass establishes on-device recognition. Record the observed engine from the run log if available, otherwise mark it unknown.

[Prepare the fixture](CONTROL_TESTING.md) once. Stop on setup errors. The following commands generate speech without using speakers.

```sh
proof=$(sh macos/Scripts/prepare-control-fixture.sh) &&
speech=$(mktemp -d) &&
say -v Samantha -r 165 -o "$speech/happy.aiff" "Complete the fixture and calculator sequence." &&
say -v Samantha -r 165 -o "$speech/deny.aiff" "Deny the final fixture action." &&
say -v Samantha -r 165 -o "$speech/cancel.aiff" "Cancel the fixture sequence." &&
say -v Samantha -r 165 -o "$speech/takeover.aiff" "Pause for user takeover." &&
say -v Samantha -r 165 -o "$speech/double-escape.aiff" "Stop the fixture with double escape." &&
say -v Samantha -r 165 -o "$speech/app-switch.aiff" "Switch apps during the fixture sequence." &&
say -v Samantha -r 165 -o "$speech/stale-element.aiff" "Replace the fixture button." &&
say -v Samantha -r 165 -o "$speech/clarification.aiff" "Clarify the fixture choice." &&
"$proof/bin/sayso-control-demo" voice "$speech/happy.aiff" "$proof"
```

Keep the test app in front. Respond within 30 seconds of each review. Enter `approve` separately for each of the first four steps after verifying the owned windows. Expect Stage scenario, Activate second app, 7 or Second fixture action, then Return to primary app. For the final prompts, use the table below. The app switch and replacement are intentional only in their named tests. Enter `cancel` to abort on any unexpected target or action.

Repeat the last command with each audio file. Recognized words select the scenario independently of the filename. Unknown requests stop before opening windows.

| File | Final inputs in order | Expected result |
|---|---|---|
| happy.aiff | `approve` | Five effects, primary fixture finished |
| deny.aiff | `deny` | Four effects, primary fixture staged |
| cancel.aiff | `approve` | Runner cancels before final dispatch, four effects |
| takeover.aiff | `takeover`, then `approve` | Old approval rejected after pause, fresh review completes |
| double-escape.aiff | `approve`, then `escape escape` | Scripted stop after four effects |
| app-switch.aiff | `approve` after the second owned app takes focus | Reject changed foreground app |
| stale-element.aiff | `approve` after the fixture replaces its button | Reject stale button |
| clarification.aiff | `2`, then `approve` | Only the alternate result appears |

For hardware proof run the following command, approve the same five expected steps and wait for the physical Escape cue. Press Esc twice within one second on the keyboard. Software events do not count.

```sh
"$proof/bin/sayso-control-demo" voice "$speech/double-escape.aiff" "$proof" --physical-escape
```

Require exit status zero, matching scenario, expected terminal state and effect count in `report.json`. Expect `cancelledDispatchRejected` to be true for cancel and double Escape. For app switch and stale element, expect a failed terminal state with a changed-target message and four effects. Inspect fixture screenshots before sharing. Keep source revision, binary hashes, audio checksums and report together. A scripted Escape run cannot establish hardware input.

To check speech independently, run from the same shell after generating the files. This uses the local route and opens no windows. Without `SAYSO_FIXTURE_SPEECH`, only text matching runs in this suite.

```sh
(cd macos && SAYSO_FIXTURE_SPEECH="$speech" swift test --filter FixtureVoiceCommandTests)
```
