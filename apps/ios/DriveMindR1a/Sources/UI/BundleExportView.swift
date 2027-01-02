import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct BundleExportView: View {
    @ObservedObject var bundleStore: DistilledBundleStore
    @ObservedObject var connections: ConnectionsSettings
    @ObservedObject var store: DriveStore
    @State private var exportURL: URL?
    @State private var exportedItems: [DistilledBundleItem] = []
    @State private var isSending = false
    @State private var isPreparing = false
    @State private var handoffStatus: String?
    @State private var showConnections = false
    @State private var copiedRoomURL: String?

    private let slopTalkClient = SlopTalkClient()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Assemble small distilled excerpts for cloud handoff. The external drive is never uploaded.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(bundleStore.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let handoffStatus {
                        Text(handoffStatus)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let copiedRoomURL {
                        Text("Room URL: \(copiedRoomURL)")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }

                Section("Selected excerpts") {
                    if bundleStore.items.isEmpty {
                        Text("Add excerpts from Drive or Chat.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(bundleStore.items) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.relativePath)
                                .font(.subheadline.weight(.semibold))
                            Text(item.sizeLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let summary = item.summary {
                                Text(summary)
                                    .font(.caption)
                            } else if bundleStore.summarizing.contains(item.id) {
                                Text("Writing summary…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("No summary. The on-device model couldn't write one.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(item.excerpt)
                                .font(.caption.monospaced())
                                .lineLimit(4)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                bundleStore.remove(id: item.id)
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                    }
                }

                Section("Send to Slop Chat") {
                    Button {
                        Task { await sendToSlopTalk() }
                    } label: {
                        if isSending {
                            Label("Sending…", systemImage: "arrow.triangle.2.circlepath")
                        } else {
                            Label("Send to Slop Chat", systemImage: "paperplane.fill")
                        }
                    }
                    .disabled(bundleStore.items.isEmpty || isSending)

                    Button("Connections…") {
                        showConnections = true
                    }

                    Text("POSTs only the distilled JSON bundle to Slop Talk v2 `/api/import/bundle` with your Keychain bearer token.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Export / Share Distilled Bundle") {
                    if let url = exportURL {
                        ShareLink(
                            item: url,
                            subject: Text("DriveMind distilled bundle"),
                            message: Text("Local excerpts only — ready for Slop Talk v2 POST /api/import/bundle or cloud LLM Shortcuts.")
                        ) {
                            Label("Export / Share Distilled Bundle", systemImage: "square.and.arrow.up")
                        }
                    } else {
                        Button(isPreparing ? "Finishing summaries…" : "Prepare shareable JSON bundle") {
                            Task { await prepareExport() }
                        }
                        .disabled(bundleStore.items.isEmpty || isPreparing)
                    }

                    Button("Clear bundle", role: .destructive) {
                        bundleStore.clear()
                        exportURL = nil
                        handoffStatus = nil
                        copiedRoomURL = nil
                    }
                    .disabled(bundleStore.items.isEmpty)
                }

                Section("Cloud handoff targets") {
                    Text("Shortcuts can still POST the JSON bundle to Slop Talk v2 or pass Markdown into Perplexity, ChatGPT, or Grok actions. Only distilled content leaves the device.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Bundle")
            .onChange(of: bundleStore.items) { _, items in
                // The last summary can land just before the export it was waited for.
                if items != exportedItems { exportURL = nil }
            }
            .sheet(isPresented: $showConnections) {
                NavigationStack {
                    ConnectionsView(settings: connections, store: store)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") { showConnections = false }
                            }
                        }
                }
            }
        }
    }

    private func prepareExport() async {
        isPreparing = true
        defer { isPreparing = false }
        await bundleStore.finishSummaries()
        do {
            let document = bundleStore.makeDocument()
            let data = try document.jsonData()
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("drivemind-distilled-bundle.json")
            try data.write(to: url, options: .atomic)
            // Also write markdown sibling for Shortcuts that prefer text.
            let mdURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("drivemind-distilled-bundle.md")
            try Data(document.markdown().utf8).write(to: mdURL, options: .atomic)
            exportedItems = document.items
            exportURL = url
        } catch {
            bundleStore.setStatus("Export failed: \(error.localizedDescription)")
        }
    }

    private func sendToSlopTalk() async {
        isSending = true
        defer { isSending = false }
        do {
            let token = try connections.slopTalkBearerToken()
            await bundleStore.finishSummaries()
            let document = bundleStore.makeDocument()
            let response = try await slopTalkClient.sendBundle(
                baseURLString: connections.slopTalkBaseURL,
                bearerToken: token,
                document: document
            )
            handoffStatus = response.message
            if let roomURL = response.roomURL {
                await openOrCopy(roomURL)
            } else {
                copiedRoomURL = nil
            }
        } catch {
            handoffStatus = error.localizedDescription
            if let slopError = error as? SlopTalkClientError, case .missingToken = slopError {
                showConnections = true
            }
        }
    }

    @MainActor
    private func openOrCopy(_ url: URL) async {
        #if canImport(UIKit)
        if UIApplication.shared.canOpenURL(url) {
            let opened = await UIApplication.shared.open(url)
            if opened {
                handoffStatus = "Opened Slop Chat"
                copiedRoomURL = url.absoluteString
                return
            }
        }
        UIPasteboard.general.string = url.absoluteString
        copiedRoomURL = url.absoluteString
        handoffStatus = "Copied Slop Chat room URL"
        #else
        copiedRoomURL = url.absoluteString
        handoffStatus = url.absoluteString
        #endif
    }
}
