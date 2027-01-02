import Foundation
import Combine

/// Main-actor UI facade. All file I/O is delegated to `DriveIOActor`.
@MainActor
final class DriveStore: ObservableObject {
    @Published private(set) var connectionState: DriveConnectionState = .disconnected
    @Published private(set) var folderLabel: String?
    @Published private(set) var hasBookmark = false
    @Published private(set) var statusText = "No folder selected"
    @Published private(set) var entries: [DriveEntry] = []
    @Published private(set) var listingTruncated = false
    @Published private(set) var listingTotal = 0
    @Published private(set) var currentRelativePath = ""
    @Published private(set) var excerpt: ApprovedExcerpt?
    @Published private(set) var indexProgress = IndexProgress()
    @Published private(set) var indexedFileCount = 0
    @Published private(set) var isBusy = false

    let io = DriveIOActor()
    private(set) var indexer: DriveIndexer
    let driveID = "primary"

    init(indexer: DriveIndexer? = nil) {
        if let indexer {
            self.indexer = indexer
        } else {
            do {
                self.indexer = try DriveIndexer()
            } catch {
                // Fallback to temporary directory so the app still launches.
                self.indexer = try! DriveIndexer(directory: FileManager.default.temporaryDirectory)
            }
        }
        hasBookmark = UserDefaults.standard.data(forKey: DriveIOActor.bookmarkKey) != nil
        if hasBookmark {
            connectionState = .bookmarkSavedDriveMissing
            statusText = "Saved folder bookmark present. Plug in the drive and tap Reconnect."
        }
        Task { await bootstrap() }
    }

    private func bootstrap() async {
        guard hasBookmark else { return }
        connectionState = .connecting
        statusText = "Connecting…"
        do {
            let label = try await io.reconnectSavedBookmark()
            folderLabel = label
            connectionState = .connected
            hasBookmark = true
            statusText = "Local folder accessible"
            await refreshListing()
            indexedFileCount = (try? await indexer.fileCount()) ?? 0
        } catch {
            connectionState = .bookmarkSavedDriveMissing
            folderLabel = nil
            hasBookmark = await io.hasSavedBookmark()
            statusText = "Saved folder unavailable (drive may be unplugged). Tap Reconnect after plugging it in."
        }
    }

    func selectFolder(_ url: URL) {
        Task {
            isBusy = true
            defer { isBusy = false }
            connectionState = .connecting
            statusText = "Connecting…"
            excerpt = nil
            do {
                let result = try await io.selectFolder(url)
                folderLabel = result.label
                let savedBookmark = await io.hasSavedBookmark()
                hasBookmark = result.bookmarkSaved || savedBookmark
                connectionState = .connected
                currentRelativePath = ""
                statusText = "Local folder accessible"
                await refreshListing()
            } catch {
                connectionState = hasBookmark ? .bookmarkSavedDriveMissing : .disconnected
                statusText = error.localizedDescription
            }
        }
    }

    func reconnect() {
        Task {
            isBusy = true
            defer { isBusy = false }
            connectionState = .connecting
            statusText = "Reconnecting…"
            do {
                let label = try await io.reconnectSavedBookmark()
                folderLabel = label
                hasBookmark = true
                connectionState = .connected
                statusText = "Local folder accessible"
                await refreshListing()
            } catch {
                let saved = await io.hasSavedBookmark()
                connectionState = saved ? .bookmarkSavedDriveMissing : .disconnected
                hasBookmark = saved
                statusText = "Reconnect failed. Plug in the drive or choose the folder again."
            }
        }
    }

    func disconnect() {
        Task {
            await indexer.requestCancel()
            await io.disconnect(clearBookmark: true)
            connectionState = .disconnected
            folderLabel = nil
            hasBookmark = false
            entries = []
            excerpt = nil
            currentRelativePath = ""
            listingTruncated = false
            listingTotal = 0
            indexedFileCount = 0
            statusText = "Disconnected. Folder permission cleared."
        }
    }

    func refreshListing() async {
        guard connectionState == .connected else { return }
        do {
            let result = try await io.listChildren(relativePath: currentRelativePath)
            entries = result.entries
            listingTruncated = result.truncated
            listingTotal = result.totalEligible
            if listingTruncated {
                statusText = "Showing first \(result.entries.count) of \(result.totalEligible) items • sorted"
            } else {
                statusText = "Local folder accessible • \(result.entries.count) items"
            }
        } catch {
            // Keep bookmark; mark missing so Reconnect remains available.
            let saved = await io.hasSavedBookmark()
            connectionState = saved ? .bookmarkSavedDriveMissing : .disconnected
            entries = []
            statusText = "Drive unavailable or permission expired. Use Reconnect or re-select in Files."
        }
    }

    func openDirectory(_ relativePath: String) {
        Task {
            currentRelativePath = relativePath
            excerpt = nil
            await refreshListing()
        }
    }

    func goUp() {
        Task {
            if currentRelativePath.isEmpty { return }
            let parts = currentRelativePath.split(separator: "/")
            currentRelativePath = parts.dropLast().joined(separator: "/")
            excerpt = nil
            await refreshListing()
        }
    }

    func readUserApproved(_ relativePath: String) {
        Task {
            excerpt = nil
            do {
                excerpt = try await io.readExcerpt(relativePath: relativePath)
                statusText = "Local preview ready • no data sent"
            } catch {
                statusText = error.localizedDescription
            }
        }
    }

    func clearExcerpt() {
        excerpt = nil
    }

    func startIndexing() {
        guard connectionState == .connected else {
            statusText = "Connect a folder before indexing."
            return
        }
        Task {
            await indexer.resetCancel()
            let label = folderLabel ?? "Drive"
            do {
                try await indexer.reindex(
                    driveID: driveID,
                    driveName: label,
                    rootLabel: label,
                    io: io
                ) { [weak self] progress in
                    Task { @MainActor in
                        guard let self else { return }
                        self.indexProgress = progress
                        // Live count climbs with each batch commit (cancel keeps partial rows).
                        self.indexedFileCount = progress.indexed
                    }
                }
                indexedFileCount = (try? await indexer.fileCount()) ?? 0
                statusText = indexProgress.message
            } catch LocalReadError.cancelled {
                indexedFileCount = (try? await indexer.fileCount()) ?? indexedFileCount
                statusText = indexProgress.message.isEmpty
                    ? "Indexing cancelled — kept \(indexedFileCount) files"
                    : indexProgress.message
            } catch {
                indexedFileCount = (try? await indexer.fileCount()) ?? indexedFileCount
                statusText = "Indexing failed: \(error.localizedDescription)"
                indexProgress.isRunning = false
                if indexProgress.lastError == nil {
                    indexProgress.lastError = error.localizedDescription
                }
            }
        }
    }

    func cancelIndexing() {
        Task { await indexer.requestCancel() }
    }

    var isConnected: Bool { connectionState == .connected }
}
