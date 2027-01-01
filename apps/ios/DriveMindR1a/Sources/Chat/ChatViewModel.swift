import Foundation
import FoundationModels

struct ChatMessage: Identifiable, Hashable {
    enum Role: Hashable {
        case user
        case assistant
        case tool
        case notice
    }

    let id = UUID()
    let role: Role
    let text: String
    var referencedPaths: [String] = []
}

struct ChatPromptChip: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let prompt: String
    let autoSend: Bool
}

@MainActor
final class ChatViewModel: ObservableObject {
    @Published var messages: [ChatMessage] = []
    @Published var input = ""
    @Published var isResponding = false
    @Published var availabilityNotice: String?
    @Published var lastToolPaths: [String] = []
    @Published var brainMode: ChatBrainMode = .local
    @Published var liveDriveMapText: String = ""
    @Published var shouldDismissKeyboard = false
    @Published var previewPath: String?
    @Published var previewExcerpt: ApprovedExcerpt?
    @Published var showConnections = false

    let promptChips: [ChatPromptChip] = [
        ChatPromptChip(
            id: "map",
            title: "Map this drive",
            prompt: "Map this drive. Use drive_stats and list_folders, then give a concise layout overview with the most useful folders and file types.",
            autoSend: true
        ),
        ChatPromptChip(
            id: "clutter",
            title: "Find clutter / duplicates",
            prompt: "Find clutter and likely duplicates. Use largest_files, recent_files, and search_filenames for copy/backup/old patterns, then suggest a short cleanup plan without deleting anything.",
            autoSend: true
        ),
        ChatPromptChip(
            id: "folder",
            title: "Summarize a folder",
            prompt: "Summarize the top-level folders on this drive. Use folder_summary on the most important ones and tell me what each seems to contain.",
            autoSend: true
        ),
        ChatPromptChip(
            id: "recent",
            title: "Recent files",
            prompt: "Show the most recent files on this drive with a one-line note about each, using recent_files and short read_file_excerpt calls only when needed.",
            autoSend: true
        ),
        ChatPromptChip(
            id: "bundle",
            title: "Build Slop Talk bundle",
            prompt: "Help me build a Slop Talk handoff bundle. Find the most relevant recent notes/docs, summarize why each matters, and use add_to_bundle on the best candidates so I can review them in Bundle.",
            autoSend: true
        )
    ]

    private var session: LanguageModelSession?
    private var sessionMapFingerprint: String?
    private let store: DriveStore
    private let bundleStore: DistilledBundleStore
    private let connections: ConnectionsSettings
    private let bundleQueue = BundleHandoffQueue()
    private var cloudHistory: [CloudChatMessage] = []
    private let cloudClient = CloudBrainClient()
    private let slopTalkClient = SlopTalkClient()

    init(
        store: DriveStore,
        bundleStore: DistilledBundleStore,
        connections: ConnectionsSettings
    ) {
        self.store = store
        self.bundleStore = bundleStore
        self.connections = connections
        refreshAvailability()
        Task { await refreshLiveDriveMap() }
    }

    var cloudBrainReady: Bool {
        connections.hasCloudAPIKey
            && !connections.cloudEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !connections.cloudModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasBundleItems: Bool {
        !bundleStore.items.isEmpty
    }

    func refreshAvailability() {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            availabilityNotice = nil
            Task { await ensureSession(forceRebuild: false) }
        case .unavailable(let reason):
            session = nil
            sessionMapFingerprint = nil
            availabilityNotice = unavailableMessage(reason)
        @unknown default:
            session = nil
            sessionMapFingerprint = nil
            availabilityNotice = "On-device model unavailable."
        }
    }

    func dismissKeyboard() {
        shouldDismissKeyboard = true
    }

    func handleTabChange(isChatVisible: Bool) {
        if !isChatVisible {
            dismissKeyboard()
        }
    }

    func refreshLiveDriveMap() async {
        let rootName = store.folderLabel ?? "Drive"
        do {
            let map = try await LiveDriveMap.build(rootName: rootName, indexer: store.indexer)
            liveDriveMapText = map.systemPromptSection()
            if brainMode == .local {
                await ensureSession(forceRebuild: true)
            }
        } catch {
            liveDriveMapText = """
            LIVE DRIVE MAP:
            Root: \(rootName)
            Indexed files unavailable (\(error.localizedDescription)).
            Use list_folders / drive_stats tools after connecting and indexing.
            """
        }
    }

    func send() {
        let prompt = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        input = ""
        dismissKeyboard()
        messages.append(ChatMessage(role: .user, text: prompt))

        guard store.isConnected else {
            messages.append(
                ChatMessage(
                    role: .notice,
                    text: "Connect a local drive folder before chatting. Indexing improves search tools."
                )
            )
            return
        }

        switch brainMode {
        case .local:
            sendLocal(prompt: prompt)
        case .cloud:
            sendCloud(prompt: prompt)
        }
    }

    func activatePromptChip(_ chip: ChatPromptChip) {
        if chip.autoSend {
            input = chip.prompt
            send()
        } else {
            input = chip.prompt
        }
    }

    func addPathToBundle(_ relativePath: String) {
        Task {
            do {
                let excerpt = try await store.io.readExcerpt(relativePath: relativePath)
                bundleStore.add(excerpt)
                messages.append(
                    ChatMessage(
                        role: .notice,
                        text: "Added \(relativePath) to distilled bundle."
                    )
                )
            } catch {
                messages.append(
                    ChatMessage(
                        role: .notice,
                        text: "Could not add \(relativePath): \(error.localizedDescription)"
                    )
                )
            }
        }
    }

    func removePathFromBundle(_ relativePath: String) {
        if let item = bundleStore.items.first(where: { $0.relativePath == relativePath }) {
            bundleStore.remove(id: item.id)
            messages.append(
                ChatMessage(role: .notice, text: "Removed \(relativePath) from distilled bundle.")
            )
        }
    }

    func isPathInBundle(_ relativePath: String) -> Bool {
        bundleStore.items.contains { $0.relativePath == relativePath }
    }

    func openPreview(for relativePath: String) {
        previewPath = relativePath
        previewExcerpt = nil
        Task {
            do {
                previewExcerpt = try await store.io.readExcerpt(relativePath: relativePath)
            } catch {
                messages.append(
                    ChatMessage(
                        role: .notice,
                        text: "Preview failed for \(relativePath): \(error.localizedDescription)"
                    )
                )
                previewPath = nil
            }
        }
    }

    func sendBundleToSlopTalk() async -> String {
        do {
            let token = try connections.slopTalkBearerToken()
            let document = bundleStore.makeDocument()
            let response = try await slopTalkClient.sendBundle(
                baseURLString: connections.slopTalkBaseURL,
                bearerToken: token,
                document: document
            )
            if let roomURL = response.roomURL {
                return "sent|\(roomURL.absoluteString)|\(response.message)"
            }
            return "ok|\(response.message)"
        } catch {
            return "error|\(error.localizedDescription)"
        }
    }

    private func sendLocal(prompt: String) {
        refreshAvailability()
        guard availabilityNotice == nil else {
            messages.append(
                ChatMessage(
                    role: .notice,
                    text: availabilityNotice ?? "On-device Apple Intelligence model is unavailable."
                )
            )
            return
        }

        isResponding = true
        Task {
            defer { isResponding = false }
            await ensureSession(forceRebuild: false)
            guard let session else {
                messages.append(
                    ChatMessage(
                        role: .notice,
                        text: availabilityNotice ?? "On-device Apple Intelligence model is unavailable."
                    )
                )
                return
            }
            do {
                let response = try await session.respond(to: prompt)
                let answer = String(describing: response.content)
                await flushBundleQueue()
                let toolPaths = PathReferenceExtractor.extract(from: String(describing: session.transcript))
                lastToolPaths = toolPaths
                if !toolPaths.isEmpty {
                    messages.append(
                        ChatMessage(
                            role: .tool,
                            text: "Referenced \(toolPaths.count) local path(s)",
                            referencedPaths: toolPaths
                        )
                    )
                }
                messages.append(
                    ChatMessage(
                        role: .assistant,
                        text: answer,
                        referencedPaths: toolPaths
                    )
                )
            } catch {
                messages.append(
                    ChatMessage(
                        role: .notice,
                        text: "Model error: \(error.localizedDescription)"
                    )
                )
            }
        }
    }

    private func sendCloud(prompt: String) {
        connections.refreshSecretFlags()
        guard cloudBrainReady else {
            messages.append(
                ChatMessage(
                    role: .notice,
                    text: "Cloud Brain needs an API key in Settings / Connections. Open Connections to configure your BYOK endpoint."
                )
            )
            showConnections = true
            return
        }

        isResponding = true
        Task {
            defer { isResponding = false }
            do {
                let apiKey = try connections.cloudAPIKey()
                let services = DriveToolServices(
                    io: store.io,
                    indexer: store.indexer,
                    bundleQueue: bundleQueue
                )
                let systemPrompt = cloudSystemPrompt()
                let result = try await cloudClient.runToolLoop(
                    endpoint: connections.cloudEndpoint,
                    apiKey: apiKey,
                    model: connections.cloudModel,
                    systemPrompt: systemPrompt,
                    history: Array(cloudHistory.suffix(12)),
                    userPrompt: prompt,
                    dispatcher: services.dispatcher
                )
                await flushBundleQueue()
                cloudHistory.append(.user(prompt))
                cloudHistory.append(.assistant(result.assistantText))
                if cloudHistory.count > 24 {
                    cloudHistory = Array(cloudHistory.suffix(24))
                }

                lastToolPaths = result.referencedPaths
                if !result.toolTrace.isEmpty {
                    messages.append(
                        ChatMessage(
                            role: .tool,
                            text: "Cloud Brain used local tools: \(result.toolTrace.joined(separator: ", "))",
                            referencedPaths: result.referencedPaths
                        )
                    )
                }
                messages.append(
                    ChatMessage(
                        role: .assistant,
                        text: result.assistantText,
                        referencedPaths: result.referencedPaths
                    )
                )
            } catch {
                messages.append(
                    ChatMessage(
                        role: .notice,
                        text: "Cloud Brain error: \(error.localizedDescription)"
                    )
                )
            }
        }
    }

    private func flushBundleQueue() async {
        let pending = await bundleQueue.drain()
        for excerpt in pending {
            bundleStore.add(excerpt)
        }
        if !pending.isEmpty {
            messages.append(
                ChatMessage(
                    role: .notice,
                    text: "Queued \(pending.count) file(s) into Bundle Drawer."
                )
            )
        }
    }

    private func ensureSession(forceRebuild: Bool) async {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            session = nil
            sessionMapFingerprint = nil
            return
        }

        if liveDriveMapText.isEmpty {
            await refreshLiveDriveMap()
        }
        let fingerprint = "\(store.folderLabel ?? "")|\(store.indexedFileCount)|\(liveDriveMapText.hashValue)"
        if !forceRebuild, session != nil, sessionMapFingerprint == fingerprint {
            return
        }

        let services = DriveToolServices(
            io: store.io,
            indexer: store.indexer,
            bundleQueue: bundleQueue
        )
        let tools = DriveToolFactory.makeTools(services: services)
        let instructions = localSystemPrompt()
        session = LanguageModelSession(tools: tools) {
            instructions
        }
        sessionMapFingerprint = fingerprint
    }

    private func localSystemPrompt() -> String {
        """
        You are DriveMind, an on-device assistant for one user-approved local drive folder.
        Use tools to inspect the drive. Never invent file contents.
        Prefer drive_stats / search_filenames / search_text / folder_summary before reading.
        Keep answers concise. Mention relative paths for any file you cite.
        Use add_to_bundle only for clearly useful handoff candidates.
        Do not suggest uploading the whole drive. Distilled excerpts are the only handoff unit.

        \(liveDriveMapText)
        """
    }

    private func cloudSystemPrompt() -> String {
        """
        You are DriveMind Cloud Brain operating against a single user-approved local drive on the user's iPhone.
        You may only learn about the drive through the provided local tools.
        Tool outputs are already bounded excerpts/metadata — never ask for whole-drive uploads.
        Prefer drive_stats, search tools, and folder_summary before read_file_excerpt.
        Cite relative paths. Use add_to_bundle for handoff candidates the user can review locally.

        \(liveDriveMapText)
        """
    }

    private func unavailableMessage(_ reason: SystemLanguageModel.Availability.UnavailableReason) -> String {
        let label = String(describing: reason)
        if label.contains("deviceNotEligible") {
            return "This device is not eligible for Apple Intelligence / on-device Foundation Models."
        }
        if label.contains("appleIntelligenceNotEnabled") {
            return "Apple Intelligence is turned off. Enable it in Settings to chat with the on-device model."
        }
        if label.contains("modelNotReady") {
            return "The on-device model is not ready yet (downloading or preparing). Try again shortly."
        }
        return "On-device Foundation Models are unavailable (\(label))."
    }
}
