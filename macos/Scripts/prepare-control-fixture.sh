#!/bin/sh
# Prepare a matched pair of offline tools. Never launch a window from this script.
set -eu
test "$#" -eq 0 || { echo "Usage: macos/Scripts/prepare-control-fixture.sh" >&2; exit 2; }
cd "$(dirname "$0")/.."
test "$(git rev-parse --show-prefix)" = "macos/" || exit 2
export SAYSO_CONTROL_BUILD_ROOT="${SAYSO_CONTROL_BUILD_ROOT:-$HOME/Library/Caches/sayso-control}"
root=$SAYSO_CONTROL_BUILD_ROOT
case "$root" in
    /*) ;;
    *) echo "SAYSO_CONTROL_BUILD_ROOT must be an absolute path" >&2; exit 2 ;;
esac
if [ "${_SAYSO_FIXTURE_LOCK:-}" != "$root/swift.lock" ]; then
    mkdir -p "$root"
    export _SAYSO_FIXTURE_LOCK="$root/swift.lock"
    exec /usr/bin/lockf -k -t 1200 "$_SAYSO_FIXTURE_LOCK" /bin/sh Scripts/prepare-control-fixture.sh
fi
unset _SAYSO_FIXTURE_LOCK
test -f Sources/SaysoControlDemoRunner/SaysoControlDemoRunner.swift || {
    echo "Missing Control fixture runner. Check branch and PR #166." >&2
    exit 1
}
proof=$(mktemp -d /tmp/sayso-control-proof.XXXXXXXX)
echo "Evidence directory: $proof" >&2
git rev-parse HEAD > "$proof/head.txt"
git status --short > "$proof/status.txt"
sw_vers > "$proof/host.txt"
swift --version >> "$proof/host.txt"

control_swift() {
    free=$(df -Pk "$root" | awk 'END {print $4}')
    echo "$free KiB free" >> "$proof/host.txt"
    test "$free" -ge 15728640 || { echo "Stop: need 15 GiB free" >&2; return 1; }
    operation=$1
    shift
    swift "$operation" --scratch-path "$root/build" -j 3 "$@"
}

suites='DesktopControlSettingTests|JevCycleConfidenceTests|ControlAXMessagingTests|ControlRunEngineTests|FixtureDemoPlannerTests|FixtureEngineTests|FixtureApplicationTests|ControlScenarioTests|FixtureVoiceCommandTests'
control_swift test --filter "$suites" > "$proof/tests.log" 2>&1 || {
    tail -50 "$proof/tests.log" >&2
    exit 1
}
tail -6 "$proof/tests.log" >&2
for check in onlyWholeScenarioRequestsAreAccepted approvalExecutesOnceAndObservesResult denialDoesNotExecute bindsOnlyLiveExpectedPIDAndApplicationPaths runsAcrossTwoApps successfulAuditWithoutVisibleEffectFails rejectsEffectAlreadyPresent cancelledRunFailsIfExecutorDoesNotCheckDispatch; do
    grep -q "$check.*passed" "$proof/tests.log" || { echo "Missing pass for $check" >&2; exit 1; }
done
control_swift build --product SaysoControlFixture >&2
control_swift build --product sayso-control-demo >&2
bin=$(control_swift build --show-bin-path)
# SwiftPM's native build description ties these binaries to this checkout.
for source in SaysoControlDemo/FixtureVoiceCommand.swift SaysoControlFixture/SaysoControlFixtureApp.swift SaysoControlDemoRunner/SaysoControlDemoRunner.swift SaysoControlDemoRunner/ScenarioCommand.swift SaysoControlDemo/ControlScenarios.swift; do
    grep -Fq "$(pwd -P)/Sources/$source" "$bin/description.json" || {
        echo "Cannot verify $source. Check the worktree and SwiftPM build description." >&2
        exit 1
    }
done
mkdir "$proof/bin"
for product in SaysoControlFixture sayso-control-demo; do
    cp "$bin/$product" "$proof/bin/"
    codesign --verify --strict "$proof/bin/$product"
done
shasum -a 256 "$proof/bin/"* > "$proof/binaries.sha256"
if [ "$(git rev-parse HEAD)" != "$(cat "$proof/head.txt")" ] ||
   ! git status --short | cmp -s - "$proof/status.txt"; then
    echo "Checkout changed during preparation. Start again on a stable revision." >&2
    git status --short >&2
    exit 1
fi
printf '%s\n' "$proof"
