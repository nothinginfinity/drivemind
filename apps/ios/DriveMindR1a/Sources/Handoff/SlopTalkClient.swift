import Foundation

struct SlopTalkImportRequest: Codable, Sendable, Equatable {
    let format: String
    let createdAt: String
    let source: String
    let note: String
    let items: [DistilledBundleItem]

    init(document: DistilledBundleDocument) {
        self.format = document.format
        self.createdAt = document.createdAt
        self.source = document.source
        self.note = document.note
        self.items = document.items
    }

    func jsonData(pretty: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

struct SlopTalkImportResponse: Sendable, Equatable {
    let roomURL: URL?
    let message: String
    let rawJSON: String

    static func parse(data: Data, httpStatus: Int) throws -> SlopTalkImportResponse {
        let raw = String(data: data, encoding: .utf8) ?? ""
        guard !data.isEmpty else {
            if (200..<300).contains(httpStatus) {
                return SlopTalkImportResponse(
                    roomURL: nil,
                    message: "Slop Talk accepted the bundle (HTTP \(httpStatus)).",
                    rawJSON: raw
                )
            }
            throw SlopTalkClientError.httpFailure(status: httpStatus, body: raw)
        }

        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let roomURL = extractRoomURL(from: object)
        let message = extractMessage(from: object) ?? (
            roomURL != nil
                ? "Bundle sent to Slop Talk."
                : "Slop Talk responded (HTTP \(httpStatus))."
        )

        if !(200..<300).contains(httpStatus) {
            throw SlopTalkClientError.httpFailure(status: httpStatus, body: message.isEmpty ? raw : message)
        }

        return SlopTalkImportResponse(roomURL: roomURL, message: message, rawJSON: raw)
    }

    private static func extractRoomURL(from object: [String: Any]?) -> URL? {
        guard let object else { return nil }
        let keys = ["roomUrl", "room_url", "url", "openUrl", "open_url", "chatUrl", "chat_url"]
        for key in keys {
            if let value = object[key] as? String,
               let url = URL(string: value),
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return url
            }
        }
        if let data = object["data"] as? [String: Any] {
            return extractRoomURL(from: data)
        }
        if let room = object["room"] as? [String: Any] {
            return extractRoomURL(from: room)
        }
        return nil
    }

    private static func extractMessage(from object: [String: Any]?) -> String? {
        guard let object else { return nil }
        for key in ["message", "status", "detail", "error"] {
            if let value = object[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }
}

enum SlopTalkClientError: LocalizedError, Sendable {
    case invalidBaseURL
    case missingToken
    case emptyBundle
    case httpFailure(status: Int, body: String)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "Slop Talk base URL is invalid."
        case .missingToken:
            return "Add a Slop Talk bearer token in Settings / Connections."
        case .emptyBundle:
            return "Bundle is empty — add at least one excerpt first."
        case .httpFailure(let status, let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Slop Talk request failed (HTTP \(status))."
            }
            return "Slop Talk request failed (HTTP \(status)): \(trimmed)"
        }
    }
}

protocol HTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

struct URLSessionHTTPClient: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await URLSession.shared.data(for: request)
    }
}

struct SlopTalkClient: Sendable {
    var httpClient: any HTTPClient = URLSessionHTTPClient()

    func makeImportRequest(
        baseURLString: String,
        bearerToken: String,
        document: DistilledBundleDocument
    ) throws -> URLRequest {
        let trimmedBase = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let base = URL(string: trimmedBase),
              let scheme = base.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw SlopTalkClientError.invalidBaseURL
        }
        let token = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw SlopTalkClientError.missingToken }
        guard !document.items.isEmpty else { throw SlopTalkClientError.emptyBundle }

        let endpoint = base.appending(path: "api/import/bundle")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("DriveMind/0.3.2", forHTTPHeaderField: "User-Agent")
        request.httpBody = try SlopTalkImportRequest(document: document).jsonData()
        return request
    }

    func sendBundle(
        baseURLString: String,
        bearerToken: String,
        document: DistilledBundleDocument
    ) async throws -> SlopTalkImportResponse {
        let request = try makeImportRequest(
            baseURLString: baseURLString,
            bearerToken: bearerToken,
            document: document
        )
        let (data, response) = try await httpClient.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return try SlopTalkImportResponse.parse(data: data, httpStatus: status)
    }
}
