#!/bin/sh
# Run a single scenario on a reserved GUI desktop using a matched build.
set -eu
usage() {
    echo "Usage: macos/Scripts/run-control-scenario.sh NAME [--physical-escape]" >&2
    exit 2
}
case "$#" in
    1|2) ;;
    *) usage ;;
esac
case "$1" in
    happy|deny|cancel|takeover|double-escape|app-switch|stale-element|clarification) ;;
    *) usage ;;
esac
if [ "$#" -eq 2 ]; then
    case "$1:$2" in
        double-escape:--physical-escape) ;;
        *) usage ;;
    esac
fi
scripts=$(CDPATH='' cd "$(dirname "$0")" && pwd)
proof=$("$scripts/prepare-control-fixture.sh" </dev/null)
exec "$proof/bin/sayso-control-demo" scenario "$1" "$proof" ${2:+"$2"}
