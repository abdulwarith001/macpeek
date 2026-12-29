# AGENTS.md — Guide for AI Coding Agents

Welcome! You are helping a developer understand, build, and install **MacPeek** on their own devices.

Website: `https://macpeek.enigmare.xyz`

## First Step (Always Do This)
Before changing any files or running build commands, **ask the user which setup they want**:
1. **Mac Remote only** (`MacPeek` iOS app + `MacPeekHost` macOS menu-bar app)
2. **Android TV Remote only** (optional EShare-based TV remote + `MacPeekTV` Android helper APK)
3. **Both** (Mac Remote + Android TV Remote)

Then read [ARCHITECTURE.md](ARCHITECTURE.md) and [SETUP.md](SETUP.md) and walk the user through their chosen path step by step.

## What This Repo Contains
- `MacPeek/` — iOS 17+ SwiftUI app (Mac screen mirroring/control, Face ID / Passcode lock, Wake-on-LAN, plus optional `MacPeek/TV/` remote UI).
- `MacPeekHost/` — macOS 14+ menu-bar host (`ScreenCaptureKit` + `VideoToolbox` H.264, `CGEvent` input injection, automatic display wake on connect).
- `Shared/` — Shared binary protocol, codecs, TLS `ECDHE-PSK` helpers, and MAC address validation (`StreamProtocol.swift`).
- `MacPeekTests/` — Unit tests (`StreamProtocolTests.swift`).
- `MacPeekTV/` — Optional pure-Java Android helper APK (~29 KB, no Gradle) for EShare-based Android TVs (tested on itel L4360N / Android 14 Go / Hi3751V350).
- `website/` — Static marketing site for `macpeek.enigmare.xyz` (Netlify). Leave it untouched during app setup.

## Hard Rules for Agents
- **Zero third-party dependencies:** Keep `MacPeek`, `MacPeekHost`, and `MacPeekTV` free of external packages.
- **Never commit secrets or signing keys:** Do not commit `MacPeekTV/*.keystore`, `MacPeekTV/build/`, personal Apple `DEVELOPMENT_TEAM` IDs, IPs, or pairing PINs.
- **Check prerequisites honestly:**
  - Installing `MacPeek` on a physical iPhone requires Xcode + the user's own Apple ID (a **free** Apple ID works, renewing every 7 days). Unsigned `.ipa` files cannot be installed directly on stock iPhones.
  - `MacPeekTV` is only for **EShare-based** Android TVs (not Samsung Tizen, LG webOS, Roku, or Apple TV). Always verify first (`dns-sd -B _eshareserver._tcp` on macOS, or check if EShare / EShareCast is installed on the TV).
- **Expect unique bundle IDs on free Apple IDs:** `MacPeek.xcodeproj` defaults to `com.personal.MacPeek` / `com.personal.MacPeekHost`. Pass `PRODUCT_BUNDLE_IDENTIFIER=com.<unique>.MacPeek` (and `...MacPeekHost`) on the CLI if Xcode reports the identifier is already taken.
- **Explain before editing:** Explain any bundle ID, signing team, or code changes to the user before applying them.
- **Keep `MacPeekHost` standalone:** Copy `MacPeekHost.app` to `/Applications/MacPeekHost.app` so it runs independently of Xcode.
- **Clean up temporary DerivedData:** Use `/tmp/MacPeekDD` (or similar) and remove it after installing.
- **Keep the changelog current:** Whenever shipping a user-facing feature, security change, or notable fix, add a concise entry (date, short summary, and commit link if pushed) to `website/changelog.html`.

## Key Commands (Reference)
- **Run unit tests (iOS Simulator — pick any installed iPhone from `xcrun simctl list devices available`):**
  ```bash
  xcodebuild test -project MacPeek.xcodeproj -scheme MacPeek -destination 'platform=iOS Simulator,name=<IPHONE_SIM_NAME>' -derivedDataPath /tmp/MacPeekTestDD -only-testing:MacPeekTests
  ```
- **Build `MacPeekHost` (macOS Release):**
  ```bash
  xcodebuild -project MacPeek.xcodeproj -scheme MacPeekHost -configuration Release DEVELOPMENT_TEAM=<TEAM_ID> PRODUCT_BUNDLE_IDENTIFIER=<MAC_BUNDLE_ID> -derivedDataPath /tmp/MacPeekHostDD build
  ```
- **Build `MacPeek` (iOS Release):**
  ```bash
  xcodebuild -project MacPeek.xcodeproj -scheme MacPeek -configuration Release -destination 'generic/platform=iOS' DEVELOPMENT_TEAM=<TEAM_ID> PRODUCT_BUNDLE_IDENTIFIER=<IOS_BUNDLE_ID> -derivedDataPath /tmp/MacPeekIOSDD -allowProvisioningUpdates build
  ```
- **Build `MacPeekTV.apk` (optional Android helper):**
  ```bash
  cd MacPeekTV && ./build.sh
  ```
  Requires OpenJDK 11+ and Android SDK (`build-tools` + `platforms/android-*`, auto-detected by `build.sh`).

## Security Notes
- Never bypass or weaken `AppLockManager` (Face ID / Passcode lock), TLS `ECDHE-PSK`, or Keychain storage unless the user explicitly asks.
- When guiding Android `adb` setup for `MacPeekTV`, always remind the user to turn **USB debugging OFF** once setup is finished.
