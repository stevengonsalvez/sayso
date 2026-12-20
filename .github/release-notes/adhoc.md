**Ad hoc signed, not notarised.** There is no Apple Developer ID behind this build, so macOS Gatekeeper blocks the first launch until you allow it.

### Install
1. Download `@BASE@.dmg` below and open it.
2. Drag **Sayso Notch** onto **Applications**.
3. First launch: right-click the app in Applications, choose **Open**, then **Open** again. Or run:
   `xattr -dr com.apple.quarantine "/Applications/Sayso Notch.app"`
4. Grant Microphone, Accessibility and Input Monitoring when asked.

Every new ad hoc build has a new code identity, so macOS forgets earlier **Accessibility**, **Microphone** and **Input Monitoring** grants. Re-grant them after each update (System Settings > Privacy & Security).

Apple silicon only, macOS 14.2 or newer. Verify downloads against `@BASE@-SHA256.txt`.
