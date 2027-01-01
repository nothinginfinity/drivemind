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

@MainActor
final class ChatViewModel: ObservableObject {
    @Published var messages: [ChatMessage] = []
    @Published var input = ""
    @Published var isResponding = false
    @Published var availabilityNotice: String?
    @Published var lastToolPaths: [String] = []

    private var session: LanguageModelSession?
    private let store: DriveStore
    private let bundleStore: DistilledBundleStore

    init(store: DriveStore, bundleStore: DistilledBundleStore) {
        self.store = store
        self.bundleStore = bundleStore
        refreshAvailability()
    }

    func refreshAvailability() {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            availabilityNotice = nil
            ensureSession()
        case .unavailable(let reason):
            session = nil
            availabilityNotice = unavailableMessage(reason)
        @unknown default:
            session = nil
            availabilityNotice = "On-device model unavailable."
        }
    }

    func send() {
        let prompt = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        input = ""
        messages.append(ChatMessage(role: .user, text: prompt))
        refreshAvailability()
        guard availabilityNotice == nil, let session else {
            messages.append(
                ChatMessage(
                    role: .notice,
                    text: availabilityNotice ?? "On-device Apple Intelligence model is unavailable."
                )
            )
            return
        }
        guard store.isConnected else {
            messages.append(
                ChatMessage(
                    role: .notice,
                    text: "Connect a local drive folder before chatting. Indexing improves search tools."
                )
            )
            return
        }

        isResponding = true
        Task {
            defer { isResponding = false }
            do {
                let response = try await session.respond(to: prompt)
                let answer = String(describing: response.content)
                let toolPaths = extractPaths(from: session.transcript)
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

    private func ensureSession() {
        if session != nil { return }
        let services = DriveToolServices(io: store.io, indexer: store.indexer)
        let tools = DriveToolFactory.makeTools(services: services)
        session = LanguageModelSession(tools: tools) {
            """
            You are DriveMind, an on-device assistant for one user-approved local drive folder.
            Use tools to list folders, search filenames, search text, and read bounded excerpts.
            Never invent file contents. Prefer search_text / search_filenames before reading.
            Keep answers concise. Mention relative paths for any file you cite.
            Do not suggest uploading the whole drive. Distilled excerpts are the only handoff unit.
            """
        }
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

    private func extractPaths(from transcript: Transcript) -> [String] {
        // Keep parsing resilient across FoundationModels transcript entry shapes.
        let text = String(describing: transcript)
        var paths: [String] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- [file]") || trimmed.hasPrefix("- [dir]") {
                let path = trimmed
                    .replacingOccurrences(of: "- [file] ", with: "")
                    .replacingOccurrences(of: "- [dir] ", with: "")
                    .components(separatedBy: " (")
                    .first
                if let path, !path.isEmpty { paths.append(path) }
            } else if trimmed.hasPrefix("file: ") {
                paths.append(String(trimmed.dropFirst(6)))
            } else if trimmed.hasPrefix("- "),
                      trimmed.contains("."),
                      !trimmed.contains("«") {
                let candidate = String(trimmed.dropFirst(2))
                    .components(separatedBy: " (")
                    .first?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                if candidate.contains("/") || candidate.contains(".") {
                    paths.append(candidate)
                }
            }
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }
}
