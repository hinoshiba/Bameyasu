import SwiftUI

@main
struct BameyasuApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var historyStore = HistoryStore()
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
                if phase == .active { historyStore.loadIfNeeded() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                historyStore.loadIfNeeded()
            }
            .tint(WorkspaceColor.ember)
        }
    }
}
