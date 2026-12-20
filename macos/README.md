# Sayso Notch (macOS)

SwiftPM + SwiftUI notch app. Apple silicon, macOS 14.2 or newer.

## Install

Releases are tagged `macos-vX.Y.Z` on the [releases page](https://github.com/stevengonsalvez/sayso/releases) (the plain `vX.Y.Z` releases are the Android app).

1. Download `Sayso-Notch-<version>-adhoc.dmg` and open it.
2. Drag **Sayso Notch** onto **Applications**.
3. First launch: right-click the app in Applications, choose **Open**, then **Open** again. Or clear the quarantine flag once:
   ```sh
   xattr -dr com.apple.quarantine "/Applications/Sayso Notch.app"
   ```
4. Grant Microphone, Accessibility and Input Monitoring when asked.

Releases are **ad hoc signed and not notarised** (no Apple Developer ID yet, see [`docs/macos-release-plan.md`](../docs/macos-release-plan.md)), which is why Gatekeeper blocks the first launch. Each new ad hoc build has a new code identity, so macOS drops earlier **Accessibility**, **Microphone** and **Input Monitoring** grants: re-grant them in System Settings > Privacy & Security after every update.

Check a download with the release's `SHA256.txt`: `shasum -a 256 -c --ignore-missing Sayso-Notch-<version>-adhoc-SHA256.txt` in the download folder.

## Build from source

```sh
cd macos
SAYSO_CODESIGN_IDENTITY="-" ./Scripts/package-app.sh     # .artifacts/Sayso Notch.app
./Scripts/make-dmg.sh .artifacts/Sayso-Notch.dmg          # drag-to-Applications DMG
```

`SAYSO_VERSION=1.2.3` stamps the version into `Info.plist`. Needs `rsvg-convert` (`brew install librsvg`).

## Cutting a release

Push a tag: `git tag macos-v1.0.35 && git push origin macos-v1.0.35`. `.github/workflows/macos-release.yml` builds the app and DMG, then attaches the DMG, a zip of the app and a SHA-256 file to a GitHub release of the same name. Adding the `SAYSO_MACOS_*` secrets from the release plan to the `macos-release` environment switches on Developer ID signing and notarisation with no workflow change.
