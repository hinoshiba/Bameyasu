import SwiftUI
import UIKit

#if DEBUG && targetEnvironment(simulator)
/// Hosted unit tests need a connected scene, but starting the regular app
/// would also open the protected assessment history.
/// UI tests launch the regular app in a separate process.
@main
@MainActor
enum SimulatorEntry {
    static func main() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil {
            UnitTestHost.main()
        } else {
            BameyasuApp.main()
        }
    }
}

@MainActor
struct UnitTestHost: App {
    private(set) static var started = false

    init() {
        Self.started = true
    }

    var body: some Scene {
        WindowGroup { Color.clear }
    }
}
#endif

#if !DEBUG || !targetEnvironment(simulator)
@main
#endif
struct BameyasuApp: App {
    @UIApplicationDelegateAdaptor(CheckPreviewPrivacy.self) private var privacy
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var historyStore = HistoryStore(
        protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable
    )
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false

    var body: some Scene {
        WindowGroup {
            Group {
                if hasCompletedOnboarding {
                    AppRootView()
                } else {
                    OnboardingView {
                        hasCompletedOnboarding = true
                    }
                }
            }
            .environmentObject(historyStore)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    historyStore.updateProtectedDataAvailability(UIApplication.shared.isProtectedDataAvailable)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                historyStore.updateProtectedDataAvailability(false)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                historyStore.updateProtectedDataAvailability(UIApplication.shared.isProtectedDataAvailable)
            }
            .tint(WorkspaceColor.ember)
        }
    }
}

/// Hide the last assessment and any presented results throughout the live
/// switcher gesture and the subsequent background snapshot. Preserve the
/// current navigation stack, measurement lifecycle and focus deadline.
@MainActor
final class CheckPreviewPrivacy: NSObject, UIApplicationDelegate {
    private final class Cover: UILabel {}

    override init() {
        super.init()
        let center = NotificationCenter.default
        for name in [UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification] {
            center.addObserver(self, selector: #selector(hideChecks), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(restoreChecks), name: UIScene.didActivateNotification, object: nil)
    }

    @objc private func hideChecks(_ note: Notification) {
        guard let scene = note.object as? UIWindowScene else { return }
        Self.cover(scene.windows)
    }

    @objc private func restoreChecks(_ note: Notification) {
        guard let scene = note.object as? UIWindowScene else { return }
        Self.restore(scene.windows)
    }

    static func cover(_ windows: [UIWindow]) {
        for window in windows where !window.isHidden && window.windowLevel == .normal {
            let label = (window.subviews.first { $0 is Cover } as? Cover) ?? Cover()
            label.text = "Bameyasu"
            label.font = .preferredFont(forTextStyle: .headline)
            label.textAlignment = .center
            label.textColor = .label
            label.backgroundColor = .systemBackground
            label.frame = window.bounds
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            label.accessibilityElementsHidden = true
            label.isUserInteractionEnabled = false
            window.addSubview(label)
        }
    }

    static func restore(_ windows: [UIWindow]) {
        for window in windows {
            for label in window.subviews where label is Cover {
                label.removeFromSuperview()
            }
        }
    }
}
