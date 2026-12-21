#!/bin/zsh
# Usage: make-dmg.sh <output.dmg>
# Wraps macos/.artifacts/Sayso Notch.app (from package-app.sh) in a drag-to-Applications DMG.
set -euo pipefail

root_dir=${0:A:h:h}
app_dir="$root_dir/.artifacts/Sayso Notch.app"
out=${1:?usage: make-dmg.sh <output.dmg>}

[[ -d "$app_dir" ]] || { print -u2 "missing $app_dir, run Scripts/package-app.sh first"; exit 1; }

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$app_dir" "$stage/Sayso Notch.app"
ln -s /Applications "$stage/Applications"

# Hosted runners sometimes answer "Resource busy"; retry a few times.
for attempt in 1 2 3; do
  hdiutil create -volname "Sayso Notch" -srcfolder "$stage" -ov -format UDZO "$out" && break
  [[ $attempt -lt 3 ]] || exit 1
  sleep 5
done

# Developer ID builds sign the DMG too; ad hoc DMGs stay unsigned.
if [[ -n "${SAYSO_DMG_SIGN_IDENTITY:-}" ]]; then
  codesign --force --timestamp --sign "$SAYSO_DMG_SIGN_IDENTITY" "$out"
fi
print -- "$out"
