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
- **60 fps hardware-accelerated H.264** (`ScreenCaptureKit` → `VideoToolbox` → `AVSampleBufferDisplayLayer`) with a seamless `Loading display…` overlay.
- **MacBook-style trackpad:** velocity acceleration, left/right buttons, long-press drag, 2-finger scroll & right-click, 1-finger scroll on display at fit scale, pinch-to-zoom, and **Auto / Portrait / Landscape** orientation with zero black flash on rotation (plus Trackpad Side selection).
- **Keyboard & shortcuts:** Dictation-friendly typing bridge + collapsible modifier/shortcut bar (`⌘`, `⌥`, `⌃`, `⇧`, arrows, copy/paste).
- **Mac Audio → iPhone:** Low-latency 48 kHz stereo PCM audio streaming with optional **Mute Mac Speakers**, instant handoff back to your Mac on background, and crash/quit mute recovery.
- **Two-way file transfers & Spotlight search:** Separate **Upload** and **Download** flows with a live home-scoped (`~`) Mac folder browser, **New Folder** creation, real camera roll filenames, inline thumbnails, long-press floating peek previews, tap-to-confirm downloads, matching **Folders** in Spotlight search, **Show Folder** jump action, and cancelable progress pill.
- **3-finger swipe-down screenshots:** Swipe down with strictly 3 fingers on the live display to snap a full-res Mac screenshot with shutter flash and Quick Look save/discard sheet.
- **Mac Apps switcher & launcher:** Top-bar shortcut listing all running and installed Mac apps with lazy cached `64×64` icons, collapsible `Open` / `All Apps` sections, search, auto-dismiss on launch/switch, and Quit / Force Quit.
- **Native Terminal (Face ID–gated):** Real interactive login shell over `openpty` with clean wrapping, backspace/redraw handling, quick keys (`Ctrl+C`, `Ctrl+D`, `Tab`, `Esc`, arrows, `Clear`), command history, output throttling, process-group cleanup, background wipe/re-lock, and host-side `Allow Remote Terminal` toggle with live session indicator.
- **System Monitor & Keep Mac Awake:** Live CPU, Memory, free Storage, Battery state, grouped app memory (with optional background processes toggle and confirmed Force Quit), and timed **Keep Mac Awake** (`30m` / `1h` / `2h` / indefinite).
- **Automatic display wake & Wake-on-LAN:** Tapping **Connect** wakes an asleep Mac display straight to the lock screen (`IOPMAssertionDeclareUserActivity`) so you can unlock from your phone. Also sends standard UDP WoL magic packets (**Wake** button) as a backup for deeper sleep.
- **Always-on background resilience & single-phone lock:** Pauses cleanly in background, reconnects smoothly on return, auto-starts `MacPeekHost` on launch, displays real iPhone model names, and enforces one active phone connection at a time.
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
- **Optional Face ID Mac Unlock:** Managed in **Session Settings → Security → Face ID Unlock**. Save your Mac login password in the iPhone's hardware Keychain gated strictly by `.biometryCurrentSet` (no passcode fallback, invalidated if Face ID changes, never synced to iCloud). Saving, updating, removing, and reading all require a live Face ID check. `MacPeekHost` refuses to type unless macOS reports `CGSSessionScreenIsLocked == true`, never touches the clipboard, and wipes buffers after use.
- **Zero cloud, zero tracking:** All traffic stays directly on your local Wi-Fi (or your private VPN like Tailscale).

## Targets & Docs
- **`MacPeek` (iOS 17+):** iPhone/iPad controller app.
- **`MacPeekHost` (macOS 14+):** Standalone menu-bar host app (`/Applications/MacPeekHost.app`).
- **`MacPeekTests`:** Unit tests for protocol framing, pairing, video config, key mapping, `hostWakeInfo`, and Wake-on-LAN magic packets.
- **`MacPeekTV`:** Optional pure-Java Android helper APK (no Gradle).

See:
- [AGENTS.md](AGENTS.md) — Rules & workflow for AI coding agents
- [FEATURES.md](FEATURES.md) — Feature map, security invariants & declined items
- [ARCHITECTURE.md](ARCHITECTURE.md) — Project structure, protocols & honest platform limits
- [SETUP.md](SETUP.md) — Step-by-step setup for Mac Remote, TV Remote, and Tailscale
- [PRIVACY.md](PRIVACY.md) — Privacy policy
- [LICENSE](LICENSE) — MIT License
