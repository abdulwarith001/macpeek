import SwiftUI
import UIKit

@MainActor
enum OrientationLock {
    static var supportedMask: UIInterfaceOrientationMask = .portrait

    static func apply(_ mask: UIInterfaceOrientationMask, preferred: UIInterfaceOrientationMask? = nil) {
        supportedMask = mask
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            return
        }

        windowScene.windows.forEach { window in
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }

        if let preferred {
            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: preferred)) { _ in }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationLock.supportedMask
    }
}

@main
struct MacPeekApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var savedMacStore = SavedMacStore()
    @State private var appLock = AppLockManager()

    var body: some Scene {
        WindowGroup {
            ZStack {
                MacListView()
                    .environment(savedMacStore)
                    .opacity(appLock.isLocked ? 0 : 1)
                    .allowsHitTesting(!appLock.isLocked)

                if appLock.isLocked || appLock.isShieldVisible {
                    AppLockView(lockManager: appLock)
                        .transition(.opacity)
                }
            }
            .onAppear {
                appLock.attachShieldIfNeeded()
                appLock.handleScenePhase(.active)
            }
            .onChange(of: scenePhase) { _, newPhase in
                appLock.handleScenePhase(newPhase)
            }
        }
    }
}

