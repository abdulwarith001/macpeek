# MacPeek Privacy Policy

**Last updated:** December 25, 2026

MacPeek and MacPeek Host are designed to keep everything strictly on your own devices.

## Data Collection
- **No cloud servers:** MacPeek does not transmit your screen, mouse movements, keystrokes, clipboard text, or pairing keys to any external server.
- **No analytics or tracking:** Neither app contains third-party analytics, crash-reporting SDKs, or advertising identifiers.
- **No accounts:** You do not need to create an account or share personal information to use MacPeek.

## Local Network & Permissions
- **Local Network (`_macpeek._tcp`, `_eshareserver._tcp`):** Used solely to discover and connect directly between your iPhone/iPad and your Mac (or optional EShare-based Android TV) over your local Wi-Fi (or your private VPN such as Tailscale).
- **Face ID / Biometrics (MacPeek):** Used strictly on-device via Apple's `LocalAuthentication` framework to lock and unlock the app. Biometric data never leaves your device.
- **Screen Recording (MacPeek Host):** Used only to encode and stream your display to your paired device while a session is active. Capture stops immediately when you disconnect.
- **Accessibility (MacPeek Host):** Used only to inject pointer, scroll, keyboard, and clipboard actions sent by your paired device.
- **Wake-on-LAN Metadata (MacPeek):** Your Mac's local network interface MAC address(es) are shared directly over the encrypted TLS session and stored locally in app storage on your iPhone solely to send local-network Wake-on-LAN magic packets. They are never uploaded anywhere.
- **MacPeekTV Helper (Optional Android TV Add-on):** Communicates strictly over your local Wi-Fi (TCP port `8125`, PIN-protected) to render the red pointer overlay, list installed TV apps, and accept remote text input. No data leaves your local network.

## Encryption & Security
- All connections between MacPeek and MacPeek Host are encrypted end-to-end using **`TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`** (forward-secret AEAD encryption).
- The 6-digit pairing PIN rotates every 2 minutes and is invalidated immediately after pairing.
- Long-term 256-bit device keys are stored exclusively in the **Apple Keychain** on both devices (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) and can be revoked at any time from the MacPeek Host menu bar.

## Contact
For questions or support, visit [macpeek.enigmare.xyz](https://macpeek.enigmare.xyz).
