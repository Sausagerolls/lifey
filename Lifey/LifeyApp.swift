import SwiftUI

@main
struct LifeyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = GameStore()
    @State private var rulesUpdates = UpdateModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environment(rulesUpdates)
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
                .onAppear { Feedback.shared.prepare() }
        }
    }
}
