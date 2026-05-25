import SwiftData
import SwiftUI

@main
struct PasteCloneApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var showOnboarding = OnboardingState.shouldRun()

    var body: some Scene {
        Settings {
            SettingsRoot(appDelegate: appDelegate)
        }
        WindowGroup("Onboarding", id: "onboarding") {
            OnboardingScene()
        }
        .windowResizability(.contentSize)
    }
}

private struct SettingsRoot: View {
    @ObservedObject var appDelegate: AppDelegate

    var body: some View {
        if let env = appDelegate.environment {
            PreferencesScene(
                excludes: env.excludes,
                sync: env.sync,
                privacy: env.privacy,
                watcher: env.watcher,
                environment: env
            )
        } else {
            ProgressView("Loading…")
                .frame(width: 320, height: 200)
        }
    }
}
