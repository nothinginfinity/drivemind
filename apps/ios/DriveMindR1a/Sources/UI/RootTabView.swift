import SwiftUI

/// Host that owns a correctly wired chat model against shared stores.
struct DriveMindRootView: View {
    @EnvironmentObject private var store: DriveStore
    @EnvironmentObject private var bundleStore: DistilledBundleStore
    @EnvironmentObject private var connections: ConnectionsSettings
    @State private var chatModel: ChatViewModel?
    @State private var selectedTab = 0

    var body: some View {
        Group {
            if let chatModel {
                TabView(selection: $selectedTab) {
                    DriveBrowserView(store: store, bundleStore: bundleStore)
                        .tabItem { Label("Drive", systemImage: "externaldrive") }
                        .tag(0)

                    ChatView(
                        viewModel: chatModel,
                        store: store,
                        connections: connections,
                        isActive: selectedTab == 1
                    )
                    .tabItem { Label("Chat", systemImage: "text.bubble") }
                    .tag(1)

                    BundleExportView(
                        bundleStore: bundleStore,
                        connections: connections,
                        store: store
                    )
                    .tabItem { Label("Bundle", systemImage: "shippingbox") }
                    .tag(2)

                    NavigationStack {
                        ConnectionsView(settings: connections, store: store)
                    }
                    .tabItem { Label("Settings", systemImage: "link") }
                    .tag(3)
                }
                .onChange(of: selectedTab) { _, newValue in
                    chatModel.handleTabChange(isChatVisible: newValue == 1)
                }
            } else {
                ProgressView("Starting DriveMind…")
            }
        }
        .onAppear {
            if chatModel == nil {
                chatModel = ChatViewModel(
                    store: store,
                    bundleStore: bundleStore,
                    connections: connections
                )
            }
        }
    }
}
