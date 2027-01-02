import SwiftUI

struct DriveBrowserView: View {
    @ObservedObject var store: DriveStore
    @ObservedObject var bundleStore: DistilledBundleStore
    @State private var showPicker = false
    @State private var showReadApproval = false
    @State private var pendingPath: String?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            List {
                Section("Connection") {
                    Label(connectionTitle, systemImage: connectionSymbol)
                        .foregroundStyle(store.isConnected ? Color.green : Color.secondary)

                    if let folder = store.folderLabel {
                        LabeledContent("Selected folder", value: folder)
                    }
                    Text(store.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Button("Choose USB-C drive folder") { showPicker = true }

                    if store.hasBookmark {
                        Button("Reconnect saved folder") { store.reconnect() }
                    }
                    if store.isConnected {
                        Button("Refresh listing") {
                            Task {
                                await store.refreshListing()
                                await store.refreshDriveOverview()
                            }
                        }
                        Button("Revoke local folder access", role: .destructive) {
                            store.disconnect()
                        }
                    }
                }

                if let overview = store.driveOverview, store.isConnected {
                    Section {
                        LabeledContent("Volume", value: overview.volume.volumeName)
                        if let total = overview.volume.totalCapacityBytes {
                            LabeledContent(
                                "Capacity",
                                value: ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                            )
                        }
                        if let available = overview.volume.availableCapacityBytes {
                            LabeledContent(
                                "Available",
                                value: ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
                            )
                        }
                        Text("Uncheck giant backup folders before indexing. Excluded folders are skipped in Phase 1 and Phase 2.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        if overview.folders.isEmpty {
                            Text("No top-level folders found.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(overview.folders) { folder in
                                Toggle(isOn: Binding(
                                    get: { folder.isIncluded },
                                    set: { store.setTopLevelFolderIncluded(folder.name, included: $0) }
                                )) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(folder.name)
                                        Text(
                                            folder.isIncluded
                                                ? "\(folder.itemCount) items · included"
                                                : "\(folder.itemCount) items · excluded / skipped"
                                        )
                                        .font(.caption2)
                                        .foregroundStyle(folder.isIncluded ? .secondary : .orange)
                                    }
                                }
                                .disabled(store.indexProgress.isRunning)
                            }
                        }
                    } header: {
                        Text("Drive Overview")
                    }
                }

                Section("Local index") {
                    Text("Two-phase SQLite index stays in the app container. Chat works after Phase 1 metadata commits. Nothing is uploaded.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    LabeledContent("Indexed files", value: "\(store.indexedFileCount)")
                    if store.pendingTextCount > 0 {
                        LabeledContent("Pending text", value: "\(store.pendingTextCount)")
                    }
                    if store.indexProgress.isRunning {
                        ProgressView {
                            Text(store.indexProgress.message)
                                .font(.footnote)
                        }
                        if store.indexProgress.chatReady {
                            Text("Chat is ready — metadata tools work while text indexes.")
                                .font(.caption2)
                                .foregroundStyle(.green)
                        }
                        if let current = store.indexProgress.currentPath, !current.isEmpty {
                            Text(current)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        HStack {
                            if store.indexProgress.isPaused {
                                Button("Resume") { store.resumeIndexing() }
                            } else {
                                Button("Pause") { store.pauseIndexing() }
                            }
                            Button("Cancel", role: .destructive) {
                                store.cancelIndexing()
                            }
                        }
                    } else {
                        Button("Build / re-index local FTS5") {
                            store.startIndexing()
                        }
                        .disabled(!store.isConnected)
                        if store.canResumeTextIndexing {
                            Button("Resume text indexing (\(store.pendingTextCount) pending)") {
                                store.resumeIndexing()
                            }
                        }
                        Text(store.indexProgress.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let diagnostic = store.indexProgress.lastError, !diagnostic.isEmpty {
                        Text(diagnostic)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                    }
                }

                Section {
                    Text("Eligible text: .txt .md .json .csv .log (+ .pdf text for indexing). Symlinks rejected. Listing is sorted before any cap.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    if !store.currentRelativePath.isEmpty {
                        Button("Up one folder") { store.goUp() }
                        LabeledContent("Path", value: store.currentRelativePath)
                    }

                    if store.listingTruncated {
                        Text("Showing first \(store.entries.count) of \(store.listingTotal) items (sorted).")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    if store.entries.isEmpty {
                        Text("No eligible items here. Select a folder, reconnect, or navigate.")
                            .foregroundStyle(.secondary)
                    }

                    ForEach(store.entries) { entry in
                        if entry.isDirectory {
                            Button {
                                store.openDirectory(entry.relativePath)
                            } label: {
                                HStack {
                                    Image(systemName: "folder")
                                    Text(entry.name)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            Button {
                                pendingPath = entry.relativePath
                                showReadApproval = true
                            } label: {
                                HStack {
                                    Image(systemName: "doc.text")
                                    VStack(alignment: .leading) {
                                        Text(entry.name)
                                            .lineLimit(2)
                                        Text(entry.relativePath)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text(ByteCountFormatter.string(
                                        fromByteCount: entry.sizeBytes,
                                        countStyle: .file
                                    ))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Browse")
                }

                if let excerpt = store.excerpt {
                    Section("Approved local excerpt") {
                        Text(excerpt.relativePath)
                            .font(.headline)
                        Text("\(excerpt.utf8Bytes) UTF-8 bytes shown (maximum 16,384).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if excerpt.isTruncated {
                            Text("Showing the bounded beginning only; the file continues.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        Text(excerpt.text)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                        Button("Add excerpt to distilled bundle") {
                            bundleStore.add(excerpt)
                        }
                        Button("Clear preview") { store.clearExcerpt() }
                    }
                }

                Section("Privacy boundary") {
                    Label("Local only • no upload • no MCP relay", systemImage: "lock.shield")
                    Text("Drive contents stay on-device. Only user-selected distilled excerpts can be shared via the system share sheet or Shortcuts.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Drive")
            .overlay {
                if scenePhase != .active, store.excerpt != nil {
                    Color.black.opacity(0.85)
                        .ignoresSafeArea()
                        .overlay {
                            Text("Preview hidden")
                                .foregroundStyle(.white)
                        }
                }
            }
            .sheet(isPresented: $showPicker) {
                FolderPicker { url in
                    store.selectFolder(url)
                    showPicker = false
                }
            }
            .alert("Approve a local file read?", isPresented: $showReadApproval) {
                Button("Cancel", role: .cancel) { pendingPath = nil }
                Button("Read locally") {
                    if let pendingPath { store.readUserApproved(pendingPath) }
                    pendingPath = nil
                }
            } message: {
                Text("Read up to 16,384 UTF-8 bytes from \(pendingPath ?? "this file")? This only displays text on your iPhone; it does not transmit anything.")
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    store.clearExcerpt()
                }
            }
        }
    }

    private var connectionTitle: String {
        switch store.connectionState {
        case .connected: return "Folder connected"
        case .connecting: return "Connecting…"
        case .bookmarkSavedDriveMissing: return "Bookmark saved — drive missing"
        case .disconnected: return "No folder connected"
        }
    }

    private var connectionSymbol: String {
        switch store.connectionState {
        case .connected: return "externaldrive.fill"
        case .connecting: return "externaldrive.badge.questionmark"
        case .bookmarkSavedDriveMissing: return "externaldrive.badge.exclamationmark"
        case .disconnected: return "externaldrive.badge.xmark"
        }
    }

}
