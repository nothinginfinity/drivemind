import SwiftUI

@main
struct DriveMindR1aApp: App {
    @StateObject private var store = DriveStore()
    @StateObject private var bundleStore = DistilledBundleStore()

    var body: some Scene {
        WindowGroup {
            DriveMindRootView()
                .environmentObject(store)
                .environmentObject(bundleStore)
        }
    }
}
