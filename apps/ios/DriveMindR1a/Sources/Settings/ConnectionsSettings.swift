import Foundation
import Combine

enum CloudBrainPreset: String, CaseIterable, Identifiable, Sendable {
    case cheaperInference
    case openRouter
    case openAI
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cheaperInference: return "Cheaper Inference"
        case .openRouter: return "OpenRouter"
        case .openAI: return "OpenAI"
        case .custom: return "Custom"
        }
    }

    var defaultEndpoint: String {
        switch self {
        case .cheaperInference:
            return "https://api.openai.com/v1"
        case .openRouter:
            return "https://openrouter.ai/api/v1"
        case .openAI:
            return "https://api.openai.com/v1"
        case .custom:
            return "https://api.openai.com/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .cheaperInference:
            return "gpt-4.1-mini"
        case .openRouter:
            return "openai/gpt-4.1-mini"
        case .openAI:
            return "gpt-4.1-mini"
        case .custom:
            return "gpt-4.1-mini"
        }
    }
}

enum ConnectionsDefaults {
    static let slopTalkBaseURL = "https://slop-talk-v2.slop-talk-apps.workers.dev"
}

@MainActor
final class ConnectionsSettings: ObservableObject {
    nonisolated static let defaultSlopTalkBaseURL = ConnectionsDefaults.slopTalkBaseURL

    @Published var slopTalkBaseURL: String {
        didSet { UserDefaults.standard.set(slopTalkBaseURL, forKey: Keys.slopTalkBaseURL) }
    }

    @Published private(set) var hasSlopTalkToken = false
    @Published var slopTalkTokenDraft = ""

    @Published var cloudPreset: CloudBrainPreset {
        didSet {
            UserDefaults.standard.set(cloudPreset.rawValue, forKey: Keys.cloudPreset)
            if cloudPreset != .custom {
                cloudEndpoint = cloudPreset.defaultEndpoint
                cloudModel = cloudPreset.defaultModel
            }
        }
    }

    @Published var cloudEndpoint: String {
        didSet { UserDefaults.standard.set(cloudEndpoint, forKey: Keys.cloudEndpoint) }
    }

    @Published var cloudModel: String {
        didSet { UserDefaults.standard.set(cloudModel, forKey: Keys.cloudModel) }
    }

    @Published private(set) var hasCloudAPIKey = false
    @Published var cloudAPIKeyDraft = ""

    @Published var statusText = ""

    init() {
        let defaults = UserDefaults.standard
        slopTalkBaseURL = defaults.string(forKey: Keys.slopTalkBaseURL) ?? Self.defaultSlopTalkBaseURL
        let presetRaw = defaults.string(forKey: Keys.cloudPreset) ?? CloudBrainPreset.openAI.rawValue
        cloudPreset = CloudBrainPreset(rawValue: presetRaw) ?? .openAI
        cloudEndpoint = defaults.string(forKey: Keys.cloudEndpoint) ?? cloudPreset.defaultEndpoint
        cloudModel = defaults.string(forKey: Keys.cloudModel) ?? cloudPreset.defaultModel
        refreshSecretFlags()
    }

    func refreshSecretFlags() {
        hasSlopTalkToken = ((try? KeychainStore.get(.slopTalkBearerToken))?.isEmpty == false)
        hasCloudAPIKey = ((try? KeychainStore.get(.cloudBrainAPIKey))?.isEmpty == false)
    }

    func saveSlopTalkToken() {
        let trimmed = slopTalkTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                try KeychainStore.delete(.slopTalkBearerToken)
                hasSlopTalkToken = false
                statusText = "Slop Talk token cleared."
            } else {
                try KeychainStore.set(trimmed, account: .slopTalkBearerToken)
                hasSlopTalkToken = true
                statusText = "Slop Talk token saved to Keychain."
            }
            slopTalkTokenDraft = ""
        } catch {
            statusText = error.localizedDescription
        }
    }

    func saveCloudAPIKey() {
        let trimmed = cloudAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                try KeychainStore.delete(.cloudBrainAPIKey)
                hasCloudAPIKey = false
                statusText = "Cloud Brain API key cleared."
            } else {
                try KeychainStore.set(trimmed, account: .cloudBrainAPIKey)
                hasCloudAPIKey = true
                statusText = "Cloud Brain API key saved to Keychain."
            }
            cloudAPIKeyDraft = ""
        } catch {
            statusText = error.localizedDescription
        }
    }

    func applyPreset(_ preset: CloudBrainPreset) {
        cloudPreset = preset
        cloudEndpoint = preset.defaultEndpoint
        cloudModel = preset.defaultModel
        statusText = "Applied \(preset.title) preset."
    }

    func slopTalkBearerToken() throws -> String {
        guard let token = try KeychainStore.get(.slopTalkBearerToken),
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SlopTalkClientError.missingToken
        }
        return token
    }

    func cloudAPIKey() throws -> String {
        guard let key = try KeychainStore.get(.cloudBrainAPIKey),
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CloudBrainClientError.missingAPIKey
        }
        return key
    }

    private enum Keys {
        static let slopTalkBaseURL = "drivemind.connections.slopTalkBaseURL"
        static let cloudPreset = "drivemind.connections.cloudPreset"
        static let cloudEndpoint = "drivemind.connections.cloudEndpoint"
        static let cloudModel = "drivemind.connections.cloudModel"
    }
}
