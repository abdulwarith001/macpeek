# Architecture

MacPeek is a pure-Swift, zero-dependency remote control suite for Apple devices, plus an optional Android TV remote module for EShare-based smart TVs.

## High-Level Layout

```text
MacPeek.xcodeproj
├── Shared/
│   └── StreamProtocol.swift        # Binary framing, codecs, MAC validation, TLS ECDHE-PSK
├── MacPeek/                        # iOS 17+ app
│   ├── MacPeekApp.swift            # Scene phase lock wiring & root view
│   ├── Models/SavedMac.swift       # Saved Mac metadata & Wake-on-LAN MAC addresses
│   ├── Services/
│   │   ├── AppLockManager.swift    # Face ID / Touch ID / Passcode gate + privacy shield + integrity checks
│   │   ├── BonjourBrowser.swift    # _macpeek._tcp. local discovery
│   │   ├── KeychainStore.swift     # Hardware-encrypted 256-bit paired keys
│   │   └── WakeOnLANService.swift  # Pure-Swift UDP magic packet broadcaster (ports 9 & 7)
│   ├── Stream/
│   │   ├── StreamClient.swift      # Low-latency TLS + H.264 stream client
│   │   └── H264VideoCanvasView.swift
│   ├── Views/
│   │   ├── MacListView.swift       # Home screen (Paired Macs, TVs, Wake, seamless handoff)
│   │   ├── RemoteSessionView.swift # Video canvas, trackpad, keyboard, modifier bar, TV switch
│   │   ├── TrackpadView.swift
│   │   ├── KeyboardInputBridge.swift
│   │   ├── MacKeyBarView.swift
│   │   └── AppLockView.swift
│   └── TV/                         # Optional EShare-based Android TV remote module
│       ├── EShareModels.swift      # Protocol constants, keycodes, key mapper, saved TV store
│       ├── EShareClient.swift      # TCP 8121 control + TCP 57395 heartbeat + swipe queue + app list
│       ├── TVDiscovery.swift       # _eshareserver._tcp Bonjour scanner
│       ├── MacPeekHelperClient.swift # TCP 8125 client for MacPeekTV helper APK
│       ├── TVPickerSheet.swift
│       └── TVRemoteView.swift      # D-pad, 60 fps Red Cursor, Apps search, Volume, Keyboard, Mac switch
├── MacPeekHost/                    # macOS 14+ menu-bar app (LSUIElement)
│   ├── MacPeekHostApp.swift
│   ├── HostServer.swift            # TLS listener, pairing, auth lockout, display wake, wake MAC reporting
│   ├── ScreenStreamer.swift        # ScreenCaptureKit -> NV12 -> VideoToolbox H.264
│   ├── H264Encoder.swift
│   └── InputInjector.swift         # CGEvent mouse, scroll, keyboard & clipboard injection
├── MacPeekTests/
│   └── StreamProtocolTests.swift
└── MacPeekTV/                      # Optional pure-Java Android helper APK (no Gradle)
    ├── AndroidManifest.xml
    ├── build.sh                    # aapt2 + javac + d8 + zipalign + apksigner
    ├── res/
    └── src/xyz/enigmare/macpeektv/
        ├── MainActivity.java       # TV setup UI + WRITE_SECURE_SETTINGS self-heal
        ├── MacPeekCursorService.java # AccessibilityService + TCP 8125 server
        └── CursorOverlayView.java  # High-contrast red arrow overlay (TYPE_ACCESSIBILITY_OVERLAY)
```

## Protocols & Ports

### MacPeek (Mac ↔ iPhone)
- **Discovery:** Bonjour `_macpeek._tcp.`
- **Transport:** TCP port `5910` wrapped in `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` (TLS 1.2, Perfect Forward Secrecy).
- **Pairing:** On-demand QR code (`macpeek://pair?...` carrying a 128-bit base64url token, 120s TTL, pairing disabled while hidden, rotated immediately after use, 5-attempt exponential lockout) exchanged for a random 256-bit device key stored in Keychain on both devices.
- **Framing:** 5-byte header (`1-byte message type` + `4-byte big-endian payload length`). Protocol version `1`.
- **Automatic Display Wake:** After auth, `MacPeekHost` checks `CGDisplayIsAsleep(CGMainDisplayID())` and calls `IOPMAssertionDeclareUserActivity(..., kIOPMUserActiveLocal, ...)` before starting `ScreenCaptureKit`, with a 10-second capture timeout so clients never hang indefinitely.
- **Wake-on-LAN Info (`hostWakeInfo = 106`):** Sent immediately after auth with active `en*` link-layer MACs (`getifaddrs`) and permanent hardware MACs (`IOKit`) to handle macOS Private Wi-Fi Address.
- **Optional Face ID Mac Unlock (`unlockMac = 16`, `lockState = 107`, `unlockResult = 108`):** Opt-in Mac login password stored in iOS Keychain with `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly` and `.biometryCurrentSet` (no passcode fallback, separate from pairing keys, deleted when the Mac is removed). `MacPeekHost` monitors `CGSessionCopyCurrentDictionary()` (`CGSSessionScreenIsLocked`), refuses to type if unlocked, injects direct `CGEvent` keystrokes (never clipboard), and wipes temporary UTF-8 buffers immediately.
- **App Lock:** `AppLockManager` locks on every `.background` transition (`0s` grace), shows a top-level `UIWindow` privacy shield while `.inactive`/`.background`, gates unlock with `LAContext.evaluatePolicy(.deviceOwnerAuthentication)` (biometrics + passcode fallback) plus a hardware-backed Keychain presence check, and performs defense-in-depth runtime jailbreak checks. It auto-prompts **once** per lock cycle so cancelling never loops.

### EShare TV Remote (Optional, TV ↔ iPhone)
- **Discovery:** Bonjour `_eshareserver._tcp`
- **EShare Control:** TCP `8121` (`\r\n\r\n`-framed ASCII commands: `auth`, `getServerInfo`, `MediaControl`, `KEYEVENT`, `GYROSCOPEEVENT`, `MIRRORTOUCHEVENT`, `GETAPPINFOSEVNET`, `STARTAPPEVNET`).
- **EShare Heartbeat:** TCP `57395` (newline JSON).
- **MacPeekTV Helper (optional):** TCP `8125` with 4-digit PIN (persisted in `SharedPreferences`), providing:
  - 60 fps bright red cursor overlay (`TYPE_ACCESSIBILITY_OVERLAY`, no `Display over other apps` toggle needed on Android Go).
  - Full app list including leanback apps omitted by EShare (e.g. Prime Video).
  - Direct text input (`ACTION_SET_TEXT`) with automatic `KEYEVENT` fallback for apps that render custom search keyboards (e.g. YouTube TV, Prime Video).
  - Click & scroll routed through EShare `MIRRORTOUCHEVENT` at exact red-arrow coordinates for Android 14 compatibility.
  - Self-healing accessibility re-enable on launch if `WRITE_SECURE_SETTINGS` was granted via `adb`.

## Honest Platform Limits
- **Mac lid-closed sleep:** Without an external display, macOS enforces clamshell sleep after a brief network wake to prevent overheating. Remote access works best with the **lid open** (even with display off & locked).
- **Mac full Shut Down:** Wake-on-LAN only wakes from **Sleep**, never from Shut Down.
- **Wi-Fi Wake-on-LAN:** Best over Ethernet or light sleep / Dark Wake (`womp = 1`). Deep sleep over Wi-Fi may require an Apple TV or HomePod Bonjour Sleep Proxy.
- **TV power-on from off:** Many EShare TVs (including the itel L4360N) cut Wi-Fi power completely in standby. Software-only phone apps cannot wake a TV with no Wi-Fi power; a physical IR blaster (~$10–$15) or HDMI-CEC device is required for IR power-on.
- **iOS distribution:** Without a paid Apple Developer account ($99/yr), free personal-team builds on a physical iPhone expire every **7 days** and must be reinstalled.
- **App lock threat model:** Client-side jailbreak checks are defense-in-depth, not mathematically unbypassable on a device where an attacker holds root access.
