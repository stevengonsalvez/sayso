# Offline Control fixture

From `macos`, build the fixture and runner:

```sh
swift build --product SaysoControlFixture
swift build --product sayso-control-demo
swift test --filter 'FixtureDemoPlannerTests|FixtureEngineTests'
```

Run once for approval and once for denial. Each run creates a unique fixture app in a fresh directory, starts its own process, and requires Accessibility access. Screenshots capture only that fixture window. Screen Recording access may also be required for screenshots.

```sh
bin_dir=$(swift build --show-bin-path)
proof_dir=$(mktemp -d /tmp/sayso-control-proof.XXXXXX)
printf 'Screenshots: %s\n' "$proof_dir"
"$bin_dir/sayso-control-demo" "$proof_dir"
```

At the review prompt, type `approve` to execute the exact reviewed step or `deny` to cancel it. Approval must show `Result: completed`; denial must preserve `Result: ready`. The program checks the fixture process and the observed result, and exits without acting for any other response. It writes `before.png` and either `after-approve.png` or `after-deny.png`.

The fixture demo is inspired by [Freefall](https://github.com/walidboulanouar/freefall), MIT licensed. No Freefall code or installer is used.
