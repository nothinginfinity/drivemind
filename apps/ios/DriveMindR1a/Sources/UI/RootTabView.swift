import SwiftUI

/// Host that owns a correctly wired chat model against shared stores.
struct DriveMindRootView: View {
    @EnvironmentObject private var store: DriveStore
    @EnvironmentObject private var bundleStore: DistilledBundleStore
    @State private var chatModel: ChatViewModel?

    var body: some View {
        Group {
            if let chatModel {
                TabView {
                    DriveBrowserView(store: store, bundleStore: bundleStore)
                        .tabItem { Label("Drive", systemImage: "externaldrive") }

                    ChatView(viewModel: chatModel, store: store)
                        .tabItem { Label("Chat", systemImage: "text.bubble") }

                    BundleExportView(bundleStore: bundleStore)
                        .tabItem { Label("Bundle", systemImage: "shippingbox") }
                }
            } else {
                ProgressView("Starting DriveMind…")
            }
        }
        .onAppear {
            if chatModel == nil {
                chatModel = ChatViewModel(store: store, bundleStore: bundleStore)
            }
        }
    }
}
