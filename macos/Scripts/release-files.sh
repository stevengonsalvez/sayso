#!/bin/zsh
# Usage: release-files.sh <outdir> <base-name>
# Expects <outdir>/<base>.dmg (from make-dmg.sh). Adds <base>.zip of the app and <base>-SHA256.txt.
set -euo pipefail

root_dir=${0:A:h:h}
out=${1:?usage: release-files.sh <outdir> <base-name>}
base=${2:?usage: release-files.sh <outdir> <base-name>}

hdiutil verify "$out/$base.dmg"
ditto -c -k --keepParent "$root_dir/.artifacts/Sayso Notch.app" "$out/$base.zip"
(cd "$out" && shasum -a 256 "$base.dmg" "$base.zip" > "$base-SHA256.txt" && cat "$base-SHA256.txt")
