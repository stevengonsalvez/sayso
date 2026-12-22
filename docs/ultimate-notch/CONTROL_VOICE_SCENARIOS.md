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

Use a remote terminal connected to the unlocked test Mac. Install Sayso's local English model first. The local route tries installed Parakeet v3 when selected, then an available FluidAudio English model. The Apple on-device fallback requires an existing Speech Recognition grant for the terminal host. The runner cannot request it. If recognition is unavailable, stop and check the installed model and permission.

Keep the terminal output alongside `report.json`. The line `Local voice selected` identifies a successful voice selection. The report alone records desktop effects and cannot distinguish speech from a named scenario. A pass establishes on-device recognition. Record engine diagnostics only if present, otherwise mark the engine unknown. The runner deliberately omits raw transcripts because it accepts arbitrary audio paths.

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

To check speech independently after generating the files, use the same locked build and disk guard. This opens no windows. Without `SAYSO_FIXTURE_SPEECH`, only text matching runs in the voice suite.

```sh
check=$(SAYSO_FIXTURE_SPEECH="$speech" sh macos/Scripts/prepare-control-fixture.sh) &&
grep 'localSpeechSelectsEachScenario.*passed' "$check/tests.log"
```
