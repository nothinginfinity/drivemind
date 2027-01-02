import XCTest
@testable import DriveMindR1a

final class CloudBrainClientTests: XCTestCase {
    func testMakeRequestNeverEmbedsAPIKeyInBody() throws {
        let client = CloudBrainClient()
        let request = try client.makeRequest(
            endpoint: "https://api.openai.com/v1",
            apiKey: "sk-test-key",
            model: "gpt-4.1-mini",
            messages: [.system("sys"), .user("hello")],
            includeTools: true
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test-key")
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["api_key"])
        XCTAssertEqual(json["model"] as? String, "gpt-4.1-mini")
        let tools = try XCTUnwrap(json["tools"] as? [Any])
        let names = tools.compactMap { tool -> String? in
            let dict = tool as? [String: Any]
            let function = dict?["function"] as? [String: Any]
            return function?["name"] as? String
        }
        XCTAssertTrue(names.contains("drive_stats"))
        XCTAssertTrue(names.contains("largest_files"))
        XCTAssertTrue(names.contains("recent_files"))
        XCTAssertTrue(names.contains("folder_summary"))
        XCTAssertTrue(names.contains("add_to_bundle"))
        XCTAssertTrue(names.contains("read_file_excerpt"))
        let bodyText = String(data: body, encoding: .utf8) ?? ""
        XCTAssertFalse(bodyText.contains("sk-test-key"))
    }

    func testToolLoopDispatchesLocalToolsWithoutNetworkSecretsInToolOutput() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-cloud-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let root = sandbox.appendingPathComponent("ROOT", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("cloud brain local tool".utf8)
            .write(to: root.appendingPathComponent("note.md"))

        let io = DriveIOActor()
        do {
            _ = try await io.selectFolder(root)
        } catch {
            throw XCTSkip("Security-scoped startAccess unavailable in this test host: \(error)")
        }
        let indexer = try DriveIndexer(directory: sandbox.appendingPathComponent("db"))
        try await indexer.reindex(
            driveID: "cloud",
            driveName: "ROOT",
            rootLabel: "ROOT",
            io: io,
            onProgress: { _ in }
        )

        let services = DriveToolServices(
            io: io,
            indexer: indexer,
            bundleQueue: BundleHandoffQueue()
        )

        let callCounter = ConcurrentCounter()
        let mock = MockHTTPClient { request in
            let callCount = await callCounter.increment()
            if callCount == 1 {
                let payload = """
                {
                  "choices": [
                    {
                      "message": {
                        "role": "assistant",
                        "content": "",
                        "tool_calls": [
                          {
                            "id": "call_1",
                            "type": "function",
                            "function": {
                              "name": "drive_stats",
                              "arguments": "{}"
                            }
                          }
                        ]
                      },
                      "finish_reason": "tool_calls"
                    }
                  ]
                }
                """
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (Data(payload.utf8), response)
            } else {
                // Ensure follow-up request includes tool output, not raw secrets.
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                XCTAssertTrue(body.contains("drive_stats") || body.contains("indexed_files") || body.contains("tool"), body)
                XCTAssertFalse(body.contains("sk-live-secret"))
                let payload = """
                {
                  "choices": [
                    {
                      "message": {
                        "role": "assistant",
                        "content": "Indexed one markdown note on the local drive."
                      },
                      "finish_reason": "stop"
                    }
                  ]
                }
                """
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (Data(payload.utf8), response)
            }
        }

        var client = CloudBrainClient()
        client.httpClient = mock
        let result = try await client.runToolLoop(
            endpoint: "https://example.com/v1",
            apiKey: "sk-live-secret",
            model: "test-model",
            systemPrompt: "system",
            history: [],
            userPrompt: "Summarize the drive",
            dispatcher: services.dispatcher
        )

        let callCount = await callCounter.value
        XCTAssertEqual(callCount, 2)
        XCTAssertTrue(result.toolTrace.contains("drive_stats"))
        XCTAssertTrue(result.assistantText.contains("markdown"))
    }

    func testBoundToolOutputCapsUTF8Bytes() {
        let huge = String(repeating: "ä", count: 20_000)
        let bounded = CloudBrainClient.boundToolOutput(huge, maxUTF8Bytes: 100)
        XCTAssertTrue(bounded.contains("[truncated local tool output]"))
        XCTAssertLessThanOrEqual(Data(bounded.utf8).count, 100 + 64)
    }

    func testPathReferenceExtractorFindsFileLines() {
        let text = """
        path: .
        - [file] notes/a.md (12 bytes)
        - notes/b.txt (3 bytes)
        file: README.md
        Queued docs/plan.md into Bundle Drawer
        - .: 5 files / 66952 bytes
        """
        let paths = PathReferenceExtractor.extract(from: text)
        XCTAssertTrue(paths.contains("notes/a.md"))
        XCTAssertTrue(paths.contains("notes/b.txt"))
        XCTAssertTrue(paths.contains("README.md"))
        XCTAssertTrue(paths.contains("docs/plan.md"))
        XCTAssertFalse(paths.contains(".: 5 files / 66952 bytes"))
    }
}

private actor ConcurrentCounter {
    private(set) var value = 0

    @discardableResult
    func increment() -> Int {
        value += 1
        return value
    }
}
