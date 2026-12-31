# AGENTS.md — Guide for AI Coding Agents

Welcome! You are helping a developer understand, build, and install **MacPeek** on their own devices.

Website: `https://macpeek.enigmare.xyz`

## First Step (Always Do This)
Before changing any files or running build commands, **ask the user which setup they want**:
1. **Mac Remote only** (`MacPeek` iOS app + `MacPeekHost` macOS menu-bar app)
2. **Android TV Remote only** (optional EShare-based TV remote + `MacPeekTV` Android helper APK)
3. **Both** (Mac Remote + Android TV Remote)

Then read [ARCHITECTURE.md](ARCHITECTURE.md), [FEATURES.md](FEATURES.md), and [SETUP.md](SETUP.md) and walk the user through their chosen path step by step.

## What This Repo Contains
- `MacPeek/` — iOS 17+ SwiftUI app (Mac screen mirroring/control, audio streaming, two-way files/search, 3-finger screenshots, auto-orientation, Apps switcher, Face ID–gated Terminal, System monitor, Keep Mac Awake, Face ID / Passcode lock, Wake-on-LAN, plus optional `MacPeek/TV/` remote UI).
- `MacPeek/Views/ProductivityViews.swift` — Native `MacTerminalView`, `MacAppSwitcherView` (lazy cached icons + collapsible sections), `MacSystemMonitorView` (grouped app memory), and `KeepMacAwakeView`.
- `MacPeekHost/` — macOS 14+ menu-bar host (`ScreenCaptureKit` + `VideoToolbox` H.264, `CGEvent` input injection, audio capture, auto display wake, `SystemTools.swift`, `TerminalSession.swift`).
- `Shared/` — Shared binary protocol, codecs, TLS `ECDHE-PSK` helpers, path/query sanitizers, and MAC address validation (`StreamProtocol.swift`).
- `MacPeekTests/` — Unit tests (`StreamProtocolTests.swift`).
- `MacPeekTV/` — Optional pure-Java Android helper APK (~29 KB, no Gradle) for EShare-based Android TVs (tested on itel L4360N / Android 14 Go / Hi3751V350).
- `website/` — Static marketing site for `macpeek.enigmare.xyz` (Netlify): `index.html`, `features.html`, `changelog.html`, `privacy.html`, and SVG/PNG brand assets. Leave it untouched during app setup.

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
- **Keep docs & changelog current:** Whenever shipping a user-facing feature, security change, or notable fix, update [FEATURES.md](FEATURES.md), [website/features.html](website/features.html) (plain-English user copy), and add a concise entry (date, short summary, and commit link if pushed) to `website/changelog.html`.
- **Check explicitly declined items:** Read [FEATURES.md](FEATURES.md) before proposing or re-adding features (for example: no `Compose Text` pad, no iPhone mic → Mac, no upload confirmation alert).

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
- When running an in-app Face ID prompt (`KeychainStore.authenticateBiometrics` or `readMacPasswordData`), always keep `AppLockManager.beginInAppBiometry()` / `endInAppBiometry()` balanced so `.inactive` does not cover the active prompt while `.background` still locks immediately.
- Keep `MacTerminalView` gated behind live Face ID with background wipe/re-lock, output throttling, process-group teardown, and `~`-scoped Spotlight search filtering (`.ssh`, `.git`, top-level `Library`/`Applications` blocked).
- Remember `Allow Remote Terminal` on `MacPeekHost` is a convenience/visibility toggle, not a hard boundary against an already-paired device with full screen control — the real boundary is the paired 256-bit key, single-phone lock, and revoking untrusted devices.
- When guiding Android `adb` setup for `MacPeekTV`, always remind the user to turn **USB debugging OFF** once setup is finished.
