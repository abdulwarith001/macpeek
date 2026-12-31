import CryptoKit
import Foundation
@preconcurrency import LocalAuthentication
import Observation
import Security
import SwiftUI
import UIKit

enum AppLockBiometryKind {
    case faceID
    case touchID
    case opticID
    case passcodeOnly

    var displayName: String {
        switch self {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        case .passcodeOnly: return "Passcode"
        }
    }

    var systemImage: String {
        switch self {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        case .passcodeOnly: return "lock.fill"
        }
    }
}

private enum DeviceIntegrity {
    static func isEnvironmentCompromised() -> Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        if ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"] != nil {
            return true
        }
        let suspiciousPaths = [
            "/Applications/Cydia.app",
            "/Applications/Sileo.app",
            "/Applications/Zebra.app",
            "/Library/MobileSubstrate/MobileSubstrate.dylib",
            "/usr/sbin/sshd",
            "/bin/bash",
            "/etc/apt",
            "/private/var/lib/apt/"
        ]
        let fm = FileManager.default
        for path in suspiciousPaths where fm.fileExists(atPath: path) {
            return true
        }
        // Check if sandbox write boundary is broken.
        let probePath = "/private/macpeek_integrity_\(UUID().uuidString)"
        do {
            try "probe".write(toFile: probePath, atomically: true, encoding: .utf8)
            try? fm.removeItem(atPath: probePath)
            return true
        } catch {
            return false
        }
        #endif
    }
}

@MainActor
@Observable
final class AppLockManager {
    private static let tokenService = "com.macpeek.applock.gate"
    private static let tokenAccount = "device-owner-token"

    private(set) var isLocked = true
    private(set) var isShieldVisible = true
    private(set) var isAuthenticating = false
    private(set) var isCompromised = false
    private(set) var authError: String?
    private(set) var biometryKind: AppLockBiometryKind = .passcodeOnly

    @ObservationIgnored private var shieldWindow: UIWindow?
    @ObservationIgnored private var needsAutoPrompt = true
    @ObservationIgnored private var awaitingAuthDismissal = false
    private static var activeInAppBiometryCount = 0

    static func beginInAppBiometry() {
        activeInAppBiometryCount += 1
    }

    static func endInAppBiometry() {
        activeInAppBiometryCount = max(0, activeInAppBiometryCount - 1)
    }

    init() {
        isCompromised = DeviceIntegrity.isEnvironmentCompromised()
        refreshBiometryKind()
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .inactive:
            // Don't cover active in-app Face ID sheets (e.g. Terminal, Mac Unlock, Save Password).
            // The App Switcher privacy cover still activates for every real app interruption.
            if !isLocked && Self.activeInAppBiometryCount > 0 {
                return
            }
            // Show privacy cover immediately so the iOS App Switcher never leaks Mac/TV screens.
            isShieldVisible = true
            updateShieldWindow()
        case .background:
            // Lock every single time the user leaves the app (zero grace period).
            guard !awaitingAuthDismissal else { return }
            isLocked = true
            isShieldVisible = true
            needsAutoPrompt = true
            authError = nil
            updateShieldWindow()
        case .active:
            isCompromised = DeviceIntegrity.isEnvironmentCompromised()
            refreshBiometryKind()
            if isLocked {
                isShieldVisible = true
                updateShieldWindow()
                // Only auto-prompt once per launch/foreground; if cancelled or failed, wait for the Unlock button.
                if needsAutoPrompt && !isAuthenticating {
                    unlock()
                }
            } else {
                isShieldVisible = false
                updateShieldWindow()
            }
        @unknown default:
            break
        }
    }

    func attachShieldIfNeeded() {
        if isLocked || isShieldVisible {
            updateShieldWindow()
        }
    }

    func unlock() {
        if isCompromised {
            isLocked = true
            isShieldVisible = true
            authError = "Modified or jailbroken environment detected. Access is locked to protect your Mac and TV."
            updateShieldWindow()
            return
        }

        guard !isAuthenticating else { return }
        needsAutoPrompt = false

        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        var policyError: NSError?

        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            isLocked = true
            isShieldVisible = true
            authError = "Set up Face ID, Touch ID, or a device Passcode in iOS Settings to unlock MacPeek."
            updateShieldWindow()
            return
        }

        biometryKind = Self.mapBiometry(context.biometryType)
        isAuthenticating = true
        awaitingAuthDismissal = true
        authError = nil

        let reason = "Unlock MacPeek to control your Mac and TV."
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { [weak self] success, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAuthenticating = false
                self.awaitingAuthDismissal = false

                guard success else {
                    self.isLocked = true
                    self.isShieldVisible = true
                    if let laError = error as? LAError {
                        switch laError.code {
                        case .userCancel, .systemCancel, .appCancel:
                            self.authError = "Unlock required to access MacPeek."
                        default:
                            self.authError = laError.localizedDescription
                        }
                    } else {
                        self.authError = error?.localizedDescription ?? "Authentication failed."
                    }
                    self.updateShieldWindow()
                    return
                }

                // Bind successful unlock to a hardware-backed Keychain token protected by passcode presence.
                guard self.verifyOrSeedKeychainGate(using: context) else {
                    self.isLocked = true
                    self.isShieldVisible = true
                    self.authError = "Could not verify secure Keychain access. Please try again."
                    self.updateShieldWindow()
                    return
                }

                guard !DeviceIntegrity.isEnvironmentCompromised() else {
                    self.isCompromised = true
                    self.isLocked = true
                    self.isShieldVisible = true
                    self.authError = "Modified or jailbroken environment detected."
                    self.updateShieldWindow()
                    return
                }

                self.isLocked = false
                self.isShieldVisible = false
                self.authError = nil
                self.updateShieldWindow()
            }
        }
    }

    private func refreshBiometryKind() {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        biometryKind = Self.mapBiometry(context.biometryType)
    }

    private static func mapBiometry(_ type: LABiometryType) -> AppLockBiometryKind {
        switch type {
        case .faceID: return .faceID
        case .touchID: return .touchID
        case .opticID: return .opticID
        default: return .passcodeOnly
        }
    }

    private func verifyOrSeedKeychainGate(using context: LAContext) -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        var readQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.tokenService,
            kSecAttrAccount as String: Self.tokenAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        readQuery[kSecUseAuthenticationContext as String] = context

        var item: CFTypeRef?
        let readStatus = SecItemCopyMatching(readQuery as CFDictionary, &item)
        if readStatus == errSecSuccess, let data = item as? Data, data.count == 32 {
            return true
        }
        if readStatus != errSecItemNotFound {
            // Reset only if unreadable after passcode/biometry reset, then re-seed below.
            let delQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.tokenService,
                kSecAttrAccount as String: Self.tokenAccount
            ]
            SecItemDelete(delQuery as CFDictionary)
        }

        var accessError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
            .userPresence,
            &accessError
        ) else {
            return false
        }

        var randomBytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes) == errSecSuccess else {
            return false
        }
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.tokenService,
            kSecAttrAccount as String: Self.tokenAccount,
            kSecValueData as String: Data(randomBytes),
            kSecAttrAccessControl as String: accessControl,
            kSecUseAuthenticationContext as String: context
        ]
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        return addStatus == errSecSuccess
        #endif
    }

    private func updateShieldWindow() {
        let shouldShow = isLocked || isShieldVisible
        if shouldShow {
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first else {
                return
            }
            if shieldWindow == nil || shieldWindow?.windowScene !== scene {
                let window = UIWindow(windowScene: scene)
                window.windowLevel = .alert + 1
                window.backgroundColor = .black
                let host = UIHostingController(rootView: AppLockView(lockManager: self))
                host.view.backgroundColor = .black
                window.rootViewController = host
                shieldWindow = window
            }
            shieldWindow?.isHidden = false
            shieldWindow?.makeKeyAndVisible()
        } else {
            shieldWindow?.isHidden = true
            shieldWindow?.resignKey()
            // Return key window focus cleanly to the main app window.
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?
                .windows
                .first(where: { $0 !== shieldWindow && !$0.isHidden })?
                .makeKey()
        }
    }
}
