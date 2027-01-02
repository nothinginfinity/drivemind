import Foundation

enum ChatBrainMode: String, CaseIterable, Identifiable, Sendable {
    case local
    case cloud

    var id: String { rawValue }

    var title: String {
        switch self {
        case .local: return "Local (On-Device 3B)"
        case .cloud: return "Cloud Brain"
        }
    }
}

struct CloudChatMessage: Codable, Sendable, Equatable {
    var role: String
    var content: String?
    var tool_calls: [CloudToolCall]?
    var tool_call_id: String?
    var name: String?

    static func system(_ text: String) -> CloudChatMessage {
        CloudChatMessage(role: "system", content: text, tool_calls: nil, tool_call_id: nil, name: nil)
    }

    static func user(_ text: String) -> CloudChatMessage {
        CloudChatMessage(role: "user", content: text, tool_calls: nil, tool_call_id: nil, name: nil)
    }

    static func assistant(_ text: String, toolCalls: [CloudToolCall]? = nil) -> CloudChatMessage {
        CloudChatMessage(role: "assistant", content: text, tool_calls: toolCalls, tool_call_id: nil, name: nil)
    }

    static func tool(id: String, name: String, content: String) -> CloudChatMessage {
        CloudChatMessage(role: "tool", content: content, tool_calls: nil, tool_call_id: id, name: name)
    }
}

struct CloudToolCall: Codable, Sendable, Equatable {
    var id: String
    var type: String
    var function: CloudToolFunction
}

struct CloudToolFunction: Codable, Sendable, Equatable {
    var name: String
    var arguments: String
}

struct CloudChatCompletionResponse: Codable, Sendable {
    struct Choice: Codable, Sendable {
        struct Message: Codable, Sendable {
            var role: String?
            var content: String?
            var tool_calls: [CloudToolCall]?
        }

        var message: Message
        var finish_reason: String?
    }

    var choices: [Choice]
}

enum CloudBrainClientError: LocalizedError, Sendable {
    case missingAPIKey
    case invalidEndpoint
    case emptyModel
    case httpFailure(status: Int, body: String)
    case noChoices
    case toolLoopExceeded(maxRounds: Int)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Add a Cloud Brain API key in Settings / Connections."
        case .invalidEndpoint:
            return "Cloud Brain endpoint URL is invalid."
        case .emptyModel:
            return "Cloud Brain model name is empty."
        case .httpFailure(let status, let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? "Cloud Brain request failed (HTTP \(status))."
                : "Cloud Brain request failed (HTTP \(status)): \(trimmed)"
        case .noChoices:
            return "Cloud Brain returned no choices."
        case .toolLoopExceeded(let maxRounds):
            return "Cloud Brain tool loop exceeded \(maxRounds) rounds."
        }
    }
}

struct CloudBrainTurnResult: Sendable {
    let assistantText: String
    let referencedPaths: [String]
    let toolTrace: [String]
}

struct CloudBrainClient: Sendable {
    var httpClient: any HTTPClient = URLSessionHTTPClient()
    var maxToolRounds: Int = 8

    func chatCompletionsURL(endpoint: String) throws -> URL {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw CloudBrainClientError.invalidEndpoint
        }
        if url.lastPathComponent == "chat" || url.path.hasSuffix("/chat/completions") {
            return url
        }
        if url.lastPathComponent == "v1" {
            url.append(path: "chat/completions")
            return url
        }
        url.append(path: "chat/completions")
        return url
    }

    func makeRequest(
        endpoint: String,
        apiKey: String,
        model: String,
        messages: [CloudChatMessage],
        includeTools: Bool
    ) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CloudBrainClientError.missingAPIKey }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { throw CloudBrainClientError.emptyModel }

        let url = try chatCompletionsURL(endpoint: endpoint)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("DriveMind/0.3.0", forHTTPHeaderField: "User-Agent")

        var payload: [String: Any] = [
            "model": trimmedModel,
            "messages": try messages.map { try Self.messageDictionary($0) },
            "temperature": 0.2
        ]
        if includeTools {
            payload["tools"] = DriveToolDispatcher.openAIToolDefinitions()
            payload["tool_choice"] = "auto"
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }

    static func messageDictionary(_ message: CloudChatMessage) throws -> [String: Any] {
        var dict: [String: Any] = ["role": message.role]
        if let content = message.content {
            dict["content"] = content
        }
        if let toolCallID = message.tool_call_id {
            dict["tool_call_id"] = toolCallID
        }
        if let name = message.name {
            dict["name"] = name
        }
        if let toolCalls = message.tool_calls {
            dict["tool_calls"] = try toolCalls.map { call -> [String: Any] in
                [
                    "id": call.id,
                    "type": call.type,
                    "function": [
                        "name": call.function.name,
                        "arguments": call.function.arguments
                    ]
                ]
            }
        }
        return dict
    }

    func runToolLoop(
        endpoint: String,
        apiKey: String,
        model: String,
        systemPrompt: String,
        history: [CloudChatMessage],
        userPrompt: String,
        dispatcher: DriveToolDispatcher
    ) async throws -> CloudBrainTurnResult {
        var messages: [CloudChatMessage] = [.system(systemPrompt)]
        messages.append(contentsOf: history)
        messages.append(.user(userPrompt))

        var referenced: [String] = []
        var toolTrace: [String] = []

        for _ in 0..<maxToolRounds {
            let request = try makeRequest(
                endpoint: endpoint,
                apiKey: apiKey,
                model: model,
                messages: messages,
                includeTools: true
            )
            let (data, response) = try await httpClient.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(status) else {
                let body = String(data: data, encoding: .utf8) ?? ""
                throw CloudBrainClientError.httpFailure(status: status, body: body)
            }

            let decoded = try JSONDecoder().decode(CloudChatCompletionResponse.self, from: data)
            guard let choice = decoded.choices.first else {
                throw CloudBrainClientError.noChoices
            }
            let message = choice.message
            let toolCalls = message.tool_calls ?? []
            let content = message.content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if toolCalls.isEmpty {
                referenced = Array(Set(referenced)).sorted()
                return CloudBrainTurnResult(
                    assistantText: content.isEmpty ? "(empty model response)" : content,
                    referencedPaths: referenced,
                    toolTrace: toolTrace
                )
            }

            messages.append(
                .assistant(
                    content,
                    toolCalls: toolCalls
                )
            )

            for call in toolCalls {
                // Never let a local tool throw abort the cloud turn — return a plain-text result.
                let output: String
                do {
                    output = try await dispatcher.invoke(
                        name: call.function.name,
                        argumentsJSON: call.function.arguments
                    )
                } catch {
                    output = DriveToolErrorFormatter.message(for: error, tool: call.function.name)
                }
                toolTrace.append("\(call.function.name)")
                referenced.append(contentsOf: PathReferenceExtractor.extract(from: output))
                // Bound tool outputs before they re-enter the cloud prompt.
                let bounded = Self.boundToolOutput(output)
                messages.append(.tool(id: call.id, name: call.function.name, content: bounded))
            }
        }

        throw CloudBrainClientError.toolLoopExceeded(maxRounds: maxToolRounds)
    }

    static func boundToolOutput(_ text: String, maxUTF8Bytes: Int = 24_000) -> String {
        let data = Data(text.utf8)
        guard data.count > maxUTF8Bytes else { return text }
        let truncated = data.prefix(maxUTF8Bytes)
        let body = String(data: truncated, encoding: .utf8)
            ?? String(decoding: truncated, as: UTF8.self)
        return body + "\n\n[truncated local tool output]"
    }
}

enum PathReferenceExtractor {
    static func extract(from text: String) -> [String] {
        var paths: [String] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- [file]") || trimmed.hasPrefix("- [dir]") {
                let path = trimmed
                    .replacingOccurrences(of: "- [file] ", with: "")
                    .replacingOccurrences(of: "- [dir] ", with: "")
                    .components(separatedBy: " (")
                    .first
                if let path, isFilePathCandidate(path) { paths.append(path) }
            } else if trimmed.hasPrefix("file: ") {
                let path = String(trimmed.dropFirst(6))
                if isFilePathCandidate(path) { paths.append(path) }
            } else if trimmed.hasPrefix("Queued ") {
                let rest = String(trimmed.dropFirst("Queued ".count))
                if let path = rest.split(separator: " ").first.map(String.init),
                   isFilePathCandidate(path) {
                    paths.append(path)
                }
            } else if trimmed.hasPrefix("- "),
                      trimmed.contains("."),
                      !trimmed.contains("«") {
                let candidate = String(trimmed.dropFirst(2))
                    .components(separatedBy: " (")
                    .first?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                if isFilePathCandidate(candidate) {
                    paths.append(candidate)
                }
            }
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    /// Rejects folder/count summary strings such as `.: 5 files` or `.: 5 files / 66952 bytes`.
    static func isFilePathCandidate(_ raw: String) -> Bool {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return false }
        if candidate == "." || candidate == ".." { return false }
        // Folder summary lines from drive_stats / folder_summary / live map.
        if candidate.range(
            of: #"^.+:\s*\d+\s+files(\s*/\s*\d+\s+bytes)?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return false
        }
        if candidate.range(
            of: #"^\d+\s+files(\s*/\s*\d+\s+bytes)?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return false
        }
        // Reject remaining summary-like "label: value" lines that are not paths.
        if candidate.contains(": ") { return false }
        // Must look like a relative file path (extension and/or slash), not prose.
        if candidate.contains("/") {
            return !candidate.contains(" files")
        }
        let name = (candidate as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        return !ext.isEmpty
    }
}
