import XCTest
@testable import DriveMindR1a

final class SlopTalkClientTests: XCTestCase {
    func testImportRequestSerializationAndHeaders() throws {
        let items = [
            DistilledBundleItem(
                relativePath: "notes/a.md",
                fileName: "a.md",
                excerpt: "hello",
                utf8Bytes: 5,
                isTruncated: false
            )
        ]
        let document = DistilledBundleDocument(items: items)
        let client = SlopTalkClient()
        let request = try client.makeImportRequest(
            baseURLString: "https://slop-talk-v2.slop-talk-apps.workers.dev/",
            bearerToken: "secret-token",
            document: document
        )

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://slop-talk-v2.slop-talk-apps.workers.dev/api/import/bundle"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")

        let body = try XCTUnwrap(request.httpBody)
        let payload = try JSONDecoder().decode(SlopTalkImportRequest.self, from: body)
        XCTAssertEqual(payload.format, DistilledBundleDocument.formatID)
        XCTAssertEqual(payload.items.count, 1)
        XCTAssertEqual(payload.items[0].relativePath, "notes/a.md")
        XCTAssertEqual(payload.source, "DriveMind")
    }

    func testImportRequestRejectsEmptyBundleAndMissingToken() {
        let client = SlopTalkClient()
        let empty = DistilledBundleDocument(items: [])
        XCTAssertThrowsError(
            try client.makeImportRequest(
                baseURLString: ConnectionsSettings.defaultSlopTalkBaseURL,
                bearerToken: "token",
                document: empty
            )
        )
        let items = [
            DistilledBundleItem(
                relativePath: "a.md",
                fileName: "a.md",
                excerpt: "x",
                utf8Bytes: 1,
                isTruncated: false
            )
        ]
        XCTAssertThrowsError(
            try client.makeImportRequest(
                baseURLString: ConnectionsSettings.defaultSlopTalkBaseURL,
                bearerToken: "   ",
                document: DistilledBundleDocument(items: items)
            )
        )
    }

    func testResponseParsingExtractsRoomURL() throws {
        let json = Data(#"{"ok":true,"roomUrl":"https://slop.example/room/abc","message":"Imported"}"#.utf8)
        let parsed = try SlopTalkImportResponse.parse(data: json, httpStatus: 200)
        XCTAssertEqual(parsed.roomURL?.absoluteString, "https://slop.example/room/abc")
        XCTAssertEqual(parsed.message, "Imported")
    }

    func testSendBundleUsesHTTPClient() async throws {
        let mock = MockHTTPClient { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
            let body = Data(#"{"room_url":"https://slop.example/r/1","status":"ready"}"#.utf8)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (body, response)
        }
        var client = SlopTalkClient()
        client.httpClient = mock
        let document = DistilledBundleDocument(
            items: [
                DistilledBundleItem(
                    relativePath: "a.md",
                    fileName: "a.md",
                    excerpt: "hi",
                    utf8Bytes: 2,
                    isTruncated: false
                )
            ]
        )
        let result = try await client.sendBundle(
            baseURLString: ConnectionsSettings.defaultSlopTalkBaseURL,
            bearerToken: "tok",
            document: document
        )
        XCTAssertEqual(result.roomURL?.absoluteString, "https://slop.example/r/1")
    }
}

struct MockHTTPClient: HTTPClient {
    let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await handler(request)
    }
}
