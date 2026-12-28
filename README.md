# MacPeek

Fast, private **60 fps Mac screen mirroring and trackpad control** from your iPhone — plus an optional **EShare Android TV remote** — built with pure Swift and native Apple frameworks (`ScreenCaptureKit`, `VideoToolbox`, `AVSampleBufferDisplayLayer`, `Network.framework`, `CryptoKit`, `Security`, `LocalAuthentication`, `SwiftUI`, `UIKit`). Zero third-party dependencies.

Website: [macpeek.enigmare.xyz](https://macpeek.enigmare.xyz)

## Quick Start with Your Coding Agent
Copy this prompt into Claude Code, Codex, Gemini/Antigravity, Cursor, or your preferred AI coding agent:

```text
Clone https://github.com/abdulwarith001/macpeek, read AGENTS.md,
ARCHITECTURE.md, and SETUP.md, then ask me whether I want to set up
the Mac remote, the optional EShare Android TV remote, or both, and
walk me through building and installing it on my devices.
```

> **Note:** Installing `MacPeek` on a physical iPhone requires Xcode and your own Apple ID (a **free** Apple ID works — reinstall every 7 days). No App Store account or paid developer membership is required.

## Highlights
### Mac Remote (`MacPeek` + `MacPeekHost`)
- **60 fps hardware-accelerated H.264** (`ScreenCaptureKit` → `VideoToolbox` → `AVSampleBufferDisplayLayer`).
- **MacBook-style trackpad:** velocity acceleration, left/right buttons, long-press drag, 2-finger scroll & right-click, 1-finger scroll on display at fit scale, pinch-to-zoom, portrait & landscape layouts.
- **Keyboard & shortcuts:** Dictation-friendly typing bridge + collapsible modifier/shortcut bar (`⌘`, `⌥`, `⌃`, `⇧`, arrows, copy/paste).
- **Automatic display wake & Wake-on-LAN:** Tapping **Connect** wakes an asleep Mac display straight to the lock screen (`IOPMAssertionDeclareUserActivity`) so you can unlock from your phone. Also sends standard UDP WoL magic packets (**Wake** button) as a backup for deeper sleep.
- **Always-on background resilience:** Pauses cleanly in background and reconnects smoothly when you return.
- **One-tap switching:** Jump between your Mac and paired TV right from the top bar or home screen.

### Optional EShare Android TV Remote (`MacPeek/TV/` + `MacPeekTV/`)
- Designed for **EShare-based Android TVs** (tested on itel L4360N / Android 14 Go / Hi3751V350).
- Clean one-handed dark remote with centered **D-pad**, **Volume** dock, **Apps** grid with search, **Power**, and **Keyboard**.
- Optional ~29 KB pure-Java **`MacPeekTV`** helper APK adds a **60 fps high-contrast red cursor**, full app discovery (including leanback apps like Prime Video), direct text input (with `KEYEVENT` fallback for YouTube TV / Prime Video), and Accessibility self-healing.

### Security
- **App Lock:** Locks every time you leave the app with **Face ID / Touch ID / Optic ID** + Passcode fallback, top-level privacy shield in the App Switcher, hardware-backed Keychain verification, and runtime integrity checks. Auto-prompts once per lock cycle (cancelling never loops).
- **End-to-end transport encryption:** `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` (TLS 1.2, Perfect Forward Secrecy).
- **One-time QR code pairing:** Hidden until you click **Pair New Device**, encodes a 128-bit random token that rotates every 2 minutes and immediately after pairing, with 5-attempt exponential lockout.
- **256-bit Device Keys:** Stored strictly in the **Apple Keychain** on both Mac and iPhone, revocable anytime from `MacPeekHost`.
- **Optional Face ID Mac Unlock:** Save your Mac login password in the iPhone's hardware Keychain gated strictly by `.biometryCurrentSet` (no passcode fallback, invalidated if Face ID changes, never synced to iCloud). `MacPeekHost` refuses to type unless macOS reports `CGSSessionScreenIsLocked == true`, never touches the clipboard, and wipes buffers after use.
- **Zero cloud, zero tracking:** All traffic stays directly on your local Wi-Fi (or your private VPN like Tailscale).

## Targets & Docs
- **`MacPeek` (iOS 17+):** iPhone/iPad controller app.
- **`MacPeekHost` (macOS 14+):** Standalone menu-bar host app (`/Applications/MacPeekHost.app`).
- **`MacPeekTests`:** Unit tests for protocol framing, pairing, video config, key mapping, `hostWakeInfo`, and Wake-on-LAN magic packets.
- **`MacPeekTV`:** Optional pure-Java Android helper APK (no Gradle).

See:
- [AGENTS.md](AGENTS.md) — Rules & workflow for AI coding agents
- [ARCHITECTURE.md](ARCHITECTURE.md) — Project structure, protocols & honest platform limits
- [SETUP.md](SETUP.md) — Step-by-step setup for Mac Remote, TV Remote, and Tailscale
- [PRIVACY.md](PRIVACY.md) — Privacy policy
- [LICENSE](LICENSE) — MIT License
