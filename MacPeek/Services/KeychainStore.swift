import Foundation
import LocalAuthentication
import Security

enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)
    case biometryUnavailable(String)
    case invalidPassword
    case authenticationCancelled
    case passwordNotFound

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            if status == errSecAuthFailed {
                return "Face ID didn't match or changed. Re-save your Mac password in Edit Mac."
            }
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "Keychain error: \(message)"
        case .biometryUnavailable(let message):
            return message
        case .invalidPassword:
            return "Enter a valid Mac password (1–1024 bytes)."
        case .authenticationCancelled:
            return "Face ID cancelled."
        case .passwordNotFound:
            return "No saved Mac password found. Add it in Edit Mac."
        }
    }
}

enum KeychainStore {
    private static let service = "com.macpeek.pairing.credentials"
    private static let passwordService = "com.macpeek.unlock.passwords"
    private static let clientIDService = "com.macpeek.device.identity"
    private static let clientIDAccount = "clientID"
    private static let clientIDLock = NSLock()

    /// Stable per-device UUID stored in Keychain (`ThisDeviceOnly`) so re-pairing the same
    /// iPhone replaces its existing entry on the Mac instead of creating duplicates.
    static func persistentClientID() -> String {
        clientIDLock.lock()
        defer { clientIDLock.unlock() }

        let readQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: clientIDService,
            kSecAttrAccount as String: clientIDAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(readQuery as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let existing = String(data: data, encoding: .utf8),
           !existing.isEmpty {
            return existing
        }

        let newID = UUID().uuidString
        let data = Data(newID.utf8)
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: clientIDService,
            kSecAttrAccount as String: clientIDAccount,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecDuplicateItem,
           SecItemCopyMatching(readQuery as CFDictionary, &item) == errSecSuccess,
           let existingData = item as? Data,
           let existing = String(data: existingData, encoding: .utf8),
           !existing.isEmpty {
            return existing
        }
        return newID
    }

    static func saveCredential(_ credential: PairedCredential, for macID: UUID) throws {
        let data = try JSONEncoder().encode(credential)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: macID.uuidString
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
            return
        }
        throw KeychainError.unexpectedStatus(updateStatus)
    }

    static func readCredential(for macID: UUID) throws -> PairedCredential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: macID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard let data = item as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(PairedCredential.self, from: data)
    }

    static func deleteCredential(for macID: UUID) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: macID.uuidString
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    // MARK: - Face ID–Protected Mac Unlock Password

    /// Verifies strict Face ID ownership before mutating a saved Mac unlock password.
    static func authenticateBiometrics(reason: String) async throws {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError) else {
            throw KeychainError.biometryUnavailable(
                authError?.localizedDescription ?? "Enable Face ID and a device passcode to manage the Mac unlock password."
            )
        }

        await MainActor.run { AppLockManager.beginInAppBiometry() }
        defer {
            Task { @MainActor in AppLockManager.endInAppBiometry() }
        }

        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
            guard ok else {
                throw KeychainError.authenticationCancelled
            }
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel:
                throw KeychainError.authenticationCancelled
            default:
                throw KeychainError.biometryUnavailable(error.localizedDescription)
            }
        }
    }

    static func saveMacPassword(_ password: String, for macID: UUID) throws {
        var data = Data(password.utf8)
        defer {
            if !data.isEmpty {
                data.resetBytes(in: 0..<data.count)
            }
        }
        guard !data.isEmpty, data.count <= 1024 else {
            throw KeychainError.invalidPassword
        }

        let authContext = LAContext()
        var authError: NSError?
        guard authContext.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError) else {
            throw KeychainError.biometryUnavailable(
                authError?.localizedDescription ?? "Enable Face ID and a device passcode to save a Mac unlock password."
            )
        }

        var accessError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
            .biometryCurrentSet,
            &accessError
        ) else {
            let msg = accessError?.takeRetainedValue().localizedDescription
                ?? "Could not create Face ID Keychain protection."
            throw KeychainError.biometryUnavailable(msg)
        }

        try deleteMacPassword(for: macID)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: passwordService,
            kSecAttrAccount as String: macID.uuidString,
            kSecValueData as String: data,
            kSecAttrAccessControl as String: accessControl
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    /// Checks whether a Face ID–gated unlock password is saved without triggering a Face ID prompt.
    static func hasMacPassword(for macID: UUID) -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: passwordService,
            kSecAttrAccount as String: macID.uuidString,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    /// Prompts Face ID and returns raw UTF-8 password bytes (caller must wipe with `resetBytes`).
    static func readMacPasswordData(for macID: UUID, reason: String) async throws -> Data {
        await MainActor.run { AppLockManager.beginInAppBiometry() }
        defer {
            Task { @MainActor in AppLockManager.endInAppBiometry() }
        }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let context = LAContext()
                context.localizedReason = reason
                context.localizedFallbackTitle = "" // Strict Face ID only, no passcode fallback button.

                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: passwordService,
                    kSecAttrAccount as String: macID.uuidString,
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecUseAuthenticationContext as String: context
                ]
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                switch status {
                case errSecSuccess:
                    guard let data = item as? Data, !data.isEmpty else {
                        continuation.resume(throwing: KeychainError.passwordNotFound)
                        return
                    }
                    continuation.resume(returning: data)
                case errSecItemNotFound:
                    continuation.resume(throwing: KeychainError.passwordNotFound)
                case errSecUserCanceled:
                    continuation.resume(throwing: KeychainError.authenticationCancelled)
                default:
                    continuation.resume(throwing: KeychainError.unexpectedStatus(status))
                }
            }
        }
    }

    static func deleteMacPassword(for macID: UUID) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: passwordService,
            kSecAttrAccount as String: macID.uuidString
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}
