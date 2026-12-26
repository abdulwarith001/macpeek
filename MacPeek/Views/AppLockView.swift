import SwiftUI

struct AppLockView: View {
    let lockManager: AppLockManager

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(white: 0.08), Color.black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer()

                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 96, height: 96)
                        .overlay(
                            Circle()
                                .stroke(Color.white.opacity(0.14), lineWidth: 1)
                        )

                    Image(systemName: lockManager.isCompromised ? "exclamationmark.shield.fill" : lockManager.biometryKind.systemImage)
                        .font(.system(size: 40, weight: .medium))
                        .foregroundStyle(lockManager.isCompromised ? .red : .white)
                }

                VStack(spacing: 8) {
                    Text(lockManager.isCompromised ? "Security Lock" : "MacPeek is Locked")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)

                    Text(subtitleText)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.62))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }

                if let error = lockManager.authError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }

                Spacer()

                if !lockManager.isCompromised {
                    Button {
                        lockManager.unlock()
                    } label: {
                        HStack(spacing: 10) {
                            if lockManager.isAuthenticating {
                                ProgressView()
                                    .tint(.black)
                            } else {
                                Image(systemName: lockManager.biometryKind.systemImage)
                                    .font(.body.weight(.semibold))
                            }
                            Text(lockManager.isAuthenticating
                                 ? "Verifying…"
                                 : "Unlock with \(lockManager.biometryKind.displayName)")
                                .font(.body.weight(.semibold))
                        }
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .disabled(lockManager.isAuthenticating)
                    .padding(.horizontal, 28)
                }

                Text("Locks automatically every time you leave MacPeek")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.4))
                    .padding(.bottom, 20)
            }
        }
        .preferredColorScheme(.dark)
    }

    private var subtitleText: String {
        if lockManager.isCompromised {
            return "Access is blocked because this device environment appears modified."
        }
        return "Authenticate with \(lockManager.biometryKind.displayName) or your iPhone Passcode to control your Mac and TV."
    }
}
