# Setup Guide

This guide is designed for both developers and AI coding agents (Claude Code, Codex, Gemini/Antigravity, Cursor, etc.).

## Prerequisites

### For Mac Remote (`MacPeek` + `MacPeekHost`)
- A **Mac running macOS 14+** with **Xcode** installed (command-line tools are not enough; full Xcode is needed for iOS signing).
- An **iPhone running iOS 17+** connected via USB (first install) or paired wirelessly with Xcode. Unlock it, tap **Trust This Computer**, and enable **Developer Mode** (`Settings → Privacy & Security → Developer Mode`, requires a reboot).
- An **Apple ID** signed into Xcode (`Xcode → Settings → Accounts`). A **free** personal Apple ID works (reinstall every 7 days).
- Mac and iPhone on the **same Wi-Fi** (or connected via a private VPN like **Tailscale** for away-from-home access).

### Additional Prerequisites for Optional TV Remote (`MacPeekTV`)
- An **EShare-based Android TV** on the same Wi-Fi. Quick check from your Mac:
  ```bash
  dns-sd -B _eshareserver._tcp
  ```
  If your TV appears (or ships with **EShare** / **EShareCast** / **i-Cast**), it’s compatible.
  - *Tested on:* itel L4360N (Android 14 Go, HiSilicon Hi3751V350 / Cultraview).
- **OpenJDK 11+**, **Android SDK** (`build-tools` + `platforms/android-*`; `build.sh` auto-detects the latest installed version), and `adb` (`brew install android-platform-tools` if missing).

---

## Path A: Set Up Mac Remote

### 1. Find your Apple Team ID & choose a unique Bundle ID
If you have a free or paid Apple ID signed into Xcode, open `MacPeek.xcodeproj` in Xcode (or find your Team ID in `security find-identity -v -p codesigning` / Xcode Accounts).
- Select the **`MacPeek`** target → *Signing & Capabilities* → pick your **Team**. If Xcode says `com.personal.MacPeek` is already taken, change it to something unique like `com.<yourname>.MacPeek`.
- Select the **`MacPeekHost`** target → *Signing & Capabilities* → pick your **Team** (and optionally update its bundle ID too, e.g. `com.<yourname>.MacPeekHost`).

*(Keep your Team ID out of git commits — pass `DEVELOPMENT_TEAM=<TEAM_ID>` and `PRODUCT_BUNDLE_IDENTIFIER=com.<yourname>.MacPeek` / `com.<yourname>.MacPeekHost` directly on the command line so you don’t need to modify `project.pbxproj`.)*

### 2. Run the unit tests (optional, recommended)
Check available iOS simulators first:
```bash
xcrun simctl list devices available | grep iPhone
```
Then run the test suite with any available simulator name:
```bash
xcodebuild test \
  -project MacPeek.xcodeproj \
  -scheme MacPeek \
  -destination 'platform=iOS Simulator,name=<IPHONE_SIM_NAME>' \
  -derivedDataPath /tmp/MacPeekTestDD \
  -only-testing:MacPeekTests
rm -rf /tmp/MacPeekTestDD
```

### 3. Build & install `MacPeekHost` on your Mac
```bash
xcodebuild \
  -project MacPeek.xcodeproj \
  -scheme MacPeekHost \
  -configuration Release \
  DEVELOPMENT_TEAM=<TEAM_ID> \
  PRODUCT_BUNDLE_IDENTIFIER=<MAC_BUNDLE_ID> \
  -derivedDataPath /tmp/MacPeekHostDD \
  build

ditto /tmp/MacPeekHostDD/Build/Products/Release/MacPeekHost.app /Applications/MacPeekHost.app
rm -rf /tmp/MacPeekHostDD
open -a /Applications/MacPeekHost.app
```
Click the **MacPeekHost** icon in your Mac's menu bar and grant:
- **Screen Recording** (`System Settings → Privacy & Security → Screen Recording`) — **quit and reopen `MacPeekHost` after toggling it on** so macOS applies the permission.
- **Accessibility** (`System Settings → Privacy & Security → Accessibility`)
- Optionally turn on **Launch at Login** and **Keep Mac Awake**.
- When pairing, click the **MacPeekHost** menu-bar icon → **Pair New Device** to show the one-time **QR code**.

### 4. Build & install `MacPeek` on your iPhone
Find your physical iPhone's **CoreDevice Identifier (UUID)** — use the `Identifier` column, not the hardware UDID:
```bash
xcrun devicectl list devices
```
Build, install, and launch:
```bash
xcodebuild \
  -project MacPeek.xcodeproj \
  -scheme MacPeek \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  DEVELOPMENT_TEAM=<TEAM_ID> \
  PRODUCT_BUNDLE_IDENTIFIER=<IOS_BUNDLE_ID> \
  -derivedDataPath /tmp/MacPeekIOSDD \
  -allowProvisioningUpdates \
  build

xcrun devicectl device install app \
  --device <IPHONE_IDENTIFIER_UUID> \
  /tmp/MacPeekIOSDD/Build/Products/Release-iphoneos/MacPeek.app

xcrun devicectl device process launch \
  --terminate-existing \
  --device <IPHONE_IDENTIFIER_UUID> \
  <IOS_BUNDLE_ID>

rm -rf /tmp/MacPeekIOSDD
```
On your iPhone:
- If using a free Apple ID, trust your developer certificate under `Settings → General → VPN & Device Management`.
- Open **MacPeek**, approve **Face ID** and **Local Network** permission.
- Tap **Scan QR** (or your Mac) in MacPeek, allow **Camera** access once, and scan the **QR code** from **MacPeekHost → Pair New Device**.

### 5. Verify Wake-on-LAN & Display Wake
- Connecting once automatically saves your Mac's MAC address(es) for Wake-on-LAN.
- Leave the Mac lid **open** (on charger if possible), put it to sleep (** → Sleep**), and tap **Connect** in MacPeek — `MacPeekHost` wakes the display straight to the lock screen so you can type your password from your phone.
- If the Mac ever drops to **Offline** in deeper sleep, tap **Wake** (or swipe left on the Mac row anytime).

### 6. Optional: Remote Access Away from Home
Install **Tailscale** on both your Mac and iPhone, connect both, then tap **`+`** in MacPeek and add your Mac's Tailscale IP (`100.x.y.z`, port `5910`). Traffic stays double-encrypted (WireGuard + ECDHE-PSK TLS).

---

## Path B: Set Up Optional Android TV Remote (`EShare`)

> Skip this path if you don't have an EShare-based Android TV.

### 1. Basic EShare Remote (No APK Needed)
1. Install `MacPeek` on your iPhone (Path A, Step 4).
2. Tap the **TV** icon at the top right of MacPeek while on the same Wi-Fi as your TV.
3. Select your discovered EShare TV (or enter its IP, port `8121`).
4. D-pad, Volume, Power (off), Home, Back, and basic app launching work immediately.

### 2. Optional `MacPeekTV` Helper APK (60 fps Red Cursor + Full App List + Direct Typing)
Build the lightweight ~29 KB pure-Java APK (generates a fresh local debug keystore automatically if missing):
```bash
cd MacPeekTV && ./build.sh
```
Output: `MacPeekTV/build/MacPeekTV.apk`.

Find your TV’s IP address under **Settings → Network → Wi-Fi** (or via `dns-sd -L "<TV_NAME>" _eshareserver._tcp` / `arp -a`).

Enable **Developer Options → USB debugging** temporarily on the TV:
- *Tip for Android 14 Go TVs (e.g. itel L4360N):* if tapping **Wireless debugging** immediately closes itself, enable **USB debugging** instead — it opens `adb` port `5555` over Wi-Fi on those firmware builds.

If an older copy signed with a different keystore is already on the TV, uninstall it first (`adb uninstall xyz.enigmare.macpeektv`) to avoid `INSTALL_FAILED_UPDATE_INCOMPATIBLE`.

Connect over Wi-Fi `adb` (`<TV_IP>:5555`), install, and grant permissions:
```bash
adb connect <TV_IP>:5555
adb install -r MacPeekTV/build/MacPeekTV.apk
adb shell pm grant xyz.enigmare.macpeektv android.permission.WRITE_SECURE_SETTINGS
adb shell appops set xyz.enigmare.macpeektv ACCESS_RESTRICTED_SETTINGS allow
adb shell dumpsys deviceidle whitelist +xyz.enigmare.macpeektv
adb shell am start -n xyz.enigmare.macpeektv/.MainActivity
```
Then:
1. If Accessibility isn’t already active on the TV screen, click **Step 1: Unlock Restricted Settings** (3-dot menu → *Allow restricted settings*) and **Step 2: Enable MacPeekTV Accessibility** inside `MacPeekTV`.
2. Read the **4-digit PIN** displayed on the TV screen.
3. In MacPeek → TV Remote → **Mouse**, enter that PIN to pair the Red Cursor helper (port `8125`).
4. **Important:** Turn **USB debugging OFF** on the TV once finished (`adb disconnect`). `MacPeekTV` self-heals its Accessibility service on launch using `WRITE_SECURE_SETTINGS` without needing `adb` again.

---

## Troubleshooting
- **7-day expiration (free Apple ID):** Re-run Path A Step 4 once every 7 days. Your paired Mac & TV settings stay intact when reinstalling over the existing app.
- **`No active display` / stuck at `Starting stream…`:** Make sure **Screen Recording** is enabled for `/Applications/MacPeekHost.app` (not an old build path), and restart `MacPeekHost`.
- **TV helper unreachable (`Connection refused` on port `8125`):** Some budget TVs kill background apps under low RAM. Tap **Wake & Reconnect** in MacPeek's Mouse tab — it launches `MacPeekTV` via EShare so it self-heals automatically.
- **TV won't turn ON from the phone:** If the TV disconnects Wi-Fi in standby, no phone-only app can wake it over Wi-Fi. A cheap Wi-Fi IR blaster (~$10–$15) or HDMI-CEC device is required.
