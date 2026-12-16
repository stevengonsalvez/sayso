# Offline Control fixture

Start with the [Control testing runbook](../../docs/ultimate-notch/CONTROL_TESTING.md) for shared build setup, expected results and recovery steps.

From the repository root, run the focused tests and prepare the fixture and runner offscreen.

```sh
proof=$(macos/Scripts/prepare-control-fixture.sh) &&
  shasum -a 256 -c "$proof/binaries.sha256"
```

**The next step opens a foreground window.** Use an available test desktop with Accessibility and screen capture permissions. Each run creates a unique fixture app in its own output directory. The runner captures only that window. Enter `deny` in Terminal for the first run and wait for the fixture to exit. Then run the second command and enter `approve`.

```sh
test -n "$proof" && mkdir "$proof/deny" && "$proof/bin/sayso-control-demo" "$proof/deny"
```

```sh
test -n "$proof" && mkdir "$proof/approve" && "$proof/bin/sayso-control-demo" "$proof/approve"
```

At the review prompt, type `approve` to execute the exact reviewed step or `deny` to cancel it. Approval must show `Result: completed`; denial must preserve `Result: ready`. The program checks the fixture process and the observed result, and exits without acting for any other response. It writes `before.png` and either `after-approve.png` or `after-deny.png`.

The fixture demo is inspired by [Freefall](https://github.com/walidboulanouar/freefall), MIT licensed. No Freefall code or installer is used.
