#!/bin/sh
# Run a single scenario on a reserved GUI desktop using a matched build.
set -eu
case "$#" in
    1|2) ;;
    *) echo "Usage: macos/Scripts/run-control-scenario.sh NAME [--physical-escape]" >&2; exit 2 ;;
esac
scripts=$(CDPATH='' cd "$(dirname "$0")" && pwd)
proof=$("$scripts/prepare-control-fixture.sh")
exec "$proof/bin/sayso-control-demo" scenario "$1" "$proof" ${2:+"$2"}
