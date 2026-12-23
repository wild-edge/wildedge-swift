import XCTest
@testable import WildEdge

final class SDKConfigTests: XCTestCase {
    private let key = "4cc25bbb-ef10-4d74-b143-a123456789ab"
    private let schema = """
    {
      "$schema": "https://json-schema.org/draft/2020-12/schema",
      "type": "object",
      "x-wildedge": {"updated_at": "old"},
      "required": ["params"],
      "additionalProperties": false,
      "properties": {
        "params": {
          "type": "object",
          "required": ["delay"],
          "additionalProperties": false,
          "properties": {
            "enabled": {"type": "boolean"},
            "delay": {"type": "integer", "minimum": 0, "maximum": 10},
            "steps": {"type": "array", "items": {"type": "string", "enum": ["a","b"]}},
            "model": {"type": "object"}
          },
          "default": {"enabled": true, "delay": 2, "steps": ["a"], "model": {"size": "tiny"}}
        }
      }
    }
    """

    private func configuredStore(logger: @escaping (String) -> Void = { _ in }) throws -> SDKConfig {
        let dsn = "https://secret@ingest.example:8443/\(key.uppercased())?token=private#fragment"
        let url = try XCTUnwrap(WildEdge.Builder.parseDsn(dsn).configURL)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ConfigProtocol.self]
        let store = SDKConfig(endpoint: url, configuration: configuration, logger: logger)
        try store.setSchema(schema)
        return store
    }

    private func configuredClient() throws -> WildEdgeClient {
        WildEdge(
            queue: EventQueue(maxSize: 1), registry: ModelRegistry(), consumer: nil,
            attachmentQueue: nil, attachmentConsumer: nil,
            attachmentConfig: .init(enabled: false, maxPerInference: 0, maxSizeBytes: 0, storageStrategy: .file, filter: nil),
            debug: false, enabledInterceptors: [], config: try configuredStore()
        )
    }

    override func tearDown() {
        ConfigProtocol.handler = nil
        ConfigProtocol.headers = nil
        super.tearDown()
    }

    func testReadDefaultsAndRefreshWithoutCredentials() async throws {
        let config = try configuredStore()
        XCTAssertNil(config.current.error)
        XCTAssertEqual(config.current.values as NSDictionary, config.defaults as NSDictionary)

        ConfigProtocol.handler = { [key] request in
            XCTAssertEqual(request.url?.absoluteString, "https://ingest.example:8443/api/sdk-configs/\(key)")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.timeoutInterval, 5)
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), Config.sdkVersion)
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Project-Secret"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (200, """
            {"updated_at":"new","config":{"params":{
              "enabled":false, "delay":0.0, "steps":[], "model":{"provider":"local"}
            }}}
            """)
        }
        let result = await config.refresh()
        XCTAssertNil(result.error)
        let params = try XCTUnwrap(result.values["params"] as? [String: Any])
        XCTAssertEqual(params["enabled"] as? Bool, false)
        XCTAssertEqual(params["delay"] as? Int, 0)
        XCTAssertEqual(params["steps"] as? [String], [])
        XCTAssertEqual(params["model"] as? [String: String], ["provider": "local", "size": "tiny"])
        XCTAssertEqual(config.current.values as NSDictionary, result.values as NSDictionary)
        XCTAssertEqual((config.defaults["params"] as? [String: Any])?["delay"] as? Int, 2)
    }

    func testOfflineFirstLaunchUsesBundledDefaultsUntilConnectionReturns() async throws {
        var warnings: [String] = []
        let config = try configuredStore { warnings.append($0) }
        let expected: NSDictionary = [
            "params": ["enabled": true, "delay": 2, "steps": ["a"], "model": ["size": "tiny"]]
        ]
        XCTAssertEqual(config.current.values as NSDictionary, expected)
        XCTAssertNil(config.current.error)

        ConfigProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let offline = await config.refresh()
        XCTAssertEqual(offline.error, .network(.notConnectedToInternet))
        XCTAssertEqual(offline.values as NSDictionary, expected)
        XCTAssertEqual(config.current.values as NSDictionary, expected)
        XCTAssertEqual(config.current.error, offline.error)
        XCTAssertEqual(warnings.count, 1)

        ConfigProtocol.handler = { _ in (200, #"{"config":{"params":{"delay":7}}}"#) }
        let online = await config.refresh()
        XCTAssertNil(online.error)
        XCTAssertNil(config.current.error)
        XCTAssertEqual((config.current.values["params"] as? [String: Any])?["delay"] as? Int, 7)
        XCTAssertEqual(config.defaults as NSDictionary, expected)
        XCTAssertEqual(warnings.count, 1)
    }

    func testInvalidOnlineConfigAfterSuccessDiscardsPreviousAndPartialOverrides() async throws {
        let config = try configuredStore()
        let defaults = config.defaults as NSDictionary
        let invalidResponses: [(String, SDKConfigError)] = [
            (#"{"config":{"params":{"enabled":false,"delay":11}}}"#, .validation("$.params.delay: above maximum")),
            (#"{"config":{"params":{"enabled":false,"steps":["a","c"]}}}"#, .validation("$.params.steps[1]: value outside enum")),
            (#"{"config":{"params":{"enabled":false}"#, .invalidResponse)
        ]

        for (body, expectedError) in invalidResponses {
            ConfigProtocol.handler = { _ in (200, #"{"config":{"params":{"delay":9}}}"#) }
            let valid = await config.refresh()
            XCTAssertNil(valid.error)
            XCTAssertNil(config.current.error)
            XCTAssertEqual((config.current.values["params"] as? [String: Any])?["delay"] as? Int, 9)

            ConfigProtocol.handler = { _ in (200, body) }
            let rejected = await config.refresh()
            XCTAssertEqual(rejected.error, expectedError, body)
            XCTAssertEqual(rejected.values as NSDictionary, defaults, body)
            XCTAssertEqual(config.current.error, expectedError, body)
            XCTAssertEqual(config.current.values as NSDictionary, defaults, body)
        }
    }

    func testGetConfigReturnsValuesOnlyAndFetchesOncePerCall() async throws {
        let client = try configuredClient()
        var requests = 0
        ConfigProtocol.handler = { _ in
            requests += 1
            return (200, #"{"config":{"params":{"delay":5}}}"#)
        }
        let settings = await client.getConfig()
        XCTAssertEqual(requests, 1)
        XCTAssertEqual((settings["params"] as? [String: Any])?["delay"] as? Int, 5)
        XCTAssertEqual(client.config.current.values as NSDictionary, settings as NSDictionary)

        ConfigProtocol.handler = { _ in
            requests += 1
            return (200, #"{"config":{"params":{"delay":"incompatible"}}}"#)
        }
        let fallback = await client.getConfig()
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(fallback as NSDictionary, client.config.defaults as NSDictionary)
        XCTAssertEqual(client.config.current.error, .validation("$.params.delay: expected integer"))
    }

    func testGetConfigWithStatusPairsEachResultWithItsOwnValidationStatus() async throws {
        let client = try configuredClient()
        let defaults = client.config.defaults as NSDictionary
        var requests = 0
        ConfigProtocol.handler = { _ in
            requests += 1
            switch requests {
            case 1: return (200, #"{"config":{"params":{"enabled":false}}}"#)
            case 2: throw URLError(.notConnectedToInternet)
            case 3: return (200, #"{"config":{"params":{"enabled":false,"delay":"incompatible"}}}"#)
            default: return (200, #"{"config":{}}"#)
            }
        }

        let (first, valid) = await client.getConfigWithStatus()
        XCTAssertTrue(valid)
        XCTAssertEqual((first["params"] as? [String: Any])?["enabled"] as? Bool, false)

        let (offline, offlineValid) = await client.getConfigWithStatus()
        XCTAssertFalse(offlineValid)
        XCTAssertEqual(offline as NSDictionary, defaults)
        XCTAssertEqual(client.config.current.error, .network(.notConnectedToInternet))

        let (invalid, accepted) = await client.getConfigWithStatus()
        XCTAssertFalse(accepted)
        XCTAssertEqual(invalid as NSDictionary, defaults)
        XCTAssertEqual(client.config.current.error, .validation("$.params.delay: expected integer"))

        // Valid remote settings can equal the defaults.
        let (recovered, recoveredValid) = await client.getConfigWithStatus()
        XCTAssertTrue(recoveredValid)
        XCTAssertEqual(recovered as NSDictionary, defaults)
        XCTAssertNil(client.config.current.error)
        XCTAssertEqual(requests, 4)
    }

    func testSharedGettersUseRegisteredDefaultsWithoutDSN() async throws {
        let client = WildEdge.initialize { $0.dsn = nil }
        defer { WildEdge.autoInit() }
        try client.config.setSchema(schema)
        let settings = await WildEdge.getConfig()
        let (withStatus, valid) = await WildEdge.getConfigWithStatus()
        XCTAssertFalse(valid)
        XCTAssertEqual(settings as NSDictionary, client.config.defaults as NSDictionary)
        XCTAssertEqual(withStatus as NSDictionary, settings as NSDictionary)
        XCTAssertEqual(client.config.current.error, .unavailable)
    }

    func testHTTPAndMalformedResponses() async throws {
        let config = try configuredStore()
        ConfigProtocol.handler = { _ in (404, #"{"config":{}}"#) }
        let missing = await config.refresh()
        XCTAssertEqual(missing.error, .httpStatus(404))
        XCTAssertEqual(missing.values as NSDictionary, config.defaults as NSDictionary)

        try config.setSchema([:])
        for body in ["oops", "[]", "{}", #"{"config":[]}"#, #"{"config":{"x":NaN}}"#, #"{"config":{"x":1e999}}"#] {
            ConfigProtocol.handler = { _ in (200, body) }
            let result = await config.refresh()
            XCTAssertEqual(result.error, .invalidResponse, body)
            XCTAssertTrue(result.values.isEmpty)
        }
        ConfigProtocol.handler = { _ in (200, #"{"config":{"x":[null, false, 1]}}"#) }
        let result = await config.refresh()
        XCTAssertNil(result.error)
    }

    func testOversizedResponseWithAndWithoutContentLengthRestoresDefaults() async throws {
        let config = try configuredStore()
        ConfigProtocol.headers = ["Content-Length": "1048577"]
        ConfigProtocol.handler = { _ in (200, #"{"config":{}}"#) }
        let declared = await config.refresh()
        XCTAssertEqual(declared.error, .responseTooLarge)
        XCTAssertEqual(declared.values as NSDictionary, config.defaults as NSDictionary)

        ConfigProtocol.headers = nil
        ConfigProtocol.handler = { _ in (200, String(repeating: " ", count: 1_048_576) + #"{"config":{}}"#) }
        let streamed = await config.refresh()
        XCTAssertEqual(streamed.error, .responseTooLarge)
        XCTAssertEqual(config.current.values as NSDictionary, config.defaults as NSDictionary)

        ConfigProtocol.handler = { _ in (200, #"{"config":{"params":{"delay":9}}}"#) }
        let recovered = await config.refresh()
        XCTAssertNil(recovered.error)
        XCTAssertEqual((recovered.values["params"] as? [String: Any])?["delay"] as? Int, 9)
    }

    func testExcessiveNestingFailsBeforeDecodingButQuotedBracketsAreSafe() async throws {
        let config = try configuredStore()
        let nested = String(repeating: "[", count: 10_000) + String(repeating: "]", count: 10_000)
        ConfigProtocol.handler = { _ in (200, "{\"config\":{},\"metadata\":\(nested)}") }
        let failure = await config.refresh()
        XCTAssertEqual(failure.error, .responseTooDeep)
        XCTAssertEqual(failure.values as NSDictionary, config.defaults as NSDictionary)

        ConfigProtocol.handler = { _ in (200, #"{"config":{},"metadata":"\"\#(nested)\\"}"#) }
        let success = await config.refresh()
        XCTAssertNil(success.error)
    }

    func testWarningsOnlyOnFailureAndOmitServerContentAndDSN() async throws {
        var warnings: [String] = []
        let config = try configuredStore { warnings.append($0) }
        ConfigProtocol.handler = { _ in (200, #"{"config":{"private-key":"sensitive-value"}}"#) }
        let invalid = await config.refresh()
        XCTAssertEqual(invalid.error, .validation("$.private-key: additional property forbidden"))
        ConfigProtocol.handler = { _ in throw URLError(.timedOut) }
        let timeout = await config.refresh()
        XCTAssertEqual(timeout.error, .network(.timedOut))
        XCTAssertEqual(timeout.values as NSDictionary, config.defaults as NSDictionary)

        ConfigProtocol.handler = { _ in (200, #"{"config":{}}"#) }
        await config.refresh()
        XCTAssertEqual(warnings.count, 2)
        for warning in warnings {
            XCTAssertTrue(warning.contains("Warning"))
            XCTAssertTrue(warning.contains("bundled defaults"))
            for value in ["secret", "private", "sensitive-value", "ingest.example", key] {
                XCTAssertFalse(warning.contains(value))
            }
        }
    }

    func testSamePublicationCanBeIncompatibleOnlyForOlderClient() async throws {
        let older = try configuredStore()
        let newer = try configuredStore()
        try newer.setSchema([
            "type": "object",
            "properties": [
                "params": [
                    "type": "object",
                    "properties": ["delay": ["type": "string"]],
                    "default": ["delay": "short"]
                ]
            ]
        ])
        ConfigProtocol.handler = { _ in
            (200, #"{"updated_at":"new","config":{"params":{"delay":"long"}}}"#)
        }
        let oldResult = await older.refresh()
        let newResult = await newer.refresh()
        XCTAssertEqual(oldResult.error, .validation("$.params.delay: expected integer"))
        XCTAssertEqual(oldResult.values as NSDictionary, older.defaults as NSDictionary)
        XCTAssertNil(newResult.error)
        XCTAssertEqual(newResult.values["params"] as? [String: String], ["delay": "long"])
    }

    func testExplicitNullWinsAndNextResponseStartsFromDefaults() async throws {
        let config = try configuredStore()
        ConfigProtocol.handler = { _ in
            (200, #"{"config":{"params":{"model":{"size":null}}}}"#)
        }
        let result = await config.refresh()
        let params = try XCTUnwrap(result.values["params"] as? [String: Any])
        XCTAssertTrue((params["model"] as? [String: Any])?["size"] is NSNull)
        ConfigProtocol.handler = { _ in (200, #"{"config":{}}"#) }
        let empty = await config.refresh()
        XCTAssertNil(empty.error)
        XCTAssertEqual(empty.values as NSDictionary, config.defaults as NSDictionary)
    }

    func testSchemaReplacementInvalidatesInFlightResponse() async throws {
        let config = try configuredStore()
        ConfigProtocol.handler = { _ in
            try config.setSchema(#"{"type":"object","properties":{"name":{"type":"string","default":"local"}}}"#)
            return (200, #"{"config":{"params":{"delay":8}}}"#)
        }
        let result = await config.refresh()
        XCTAssertEqual(result.error, .superseded)
        XCTAssertNil(config.current.error)
        XCTAssertEqual(config.current.values as? [String: String], ["name": "local"])
    }

    func testNoopClientsHaveIndependentDefaultsAndClosedClientsSkipRequests() async throws {
        let client: WildEdgeClient = NoopWildEdgeClient()
        try client.config.setSchema(schema)
        let result = await client.config.refresh()
        XCTAssertEqual(result.error, .unavailable)
        XCTAssertFalse(result.values.isEmpty)
        XCTAssertEqual(result.values as NSDictionary, client.config.defaults as NSDictionary)
        XCTAssertTrue(NoopWildEdgeClient().config.defaults.isEmpty)

        for dsn in ["https://secret@example.org/old-key", "ftp://secret@example.org/\(key)", "https://secret@example.org"] {
            XCTAssertNil(try WildEdge.Builder.parseDsn(dsn).configURL)
        }
        let config = try configuredStore()
        config.close()
        let closed = await config.refresh()
        XCTAssertEqual(closed.error, .unavailable)
    }

    func testInvalidSchemaOrDefaultsDoNotReplacePreviousSchema() throws {
        let config = SDKConfig()
        try config.setSchema(schema)
        let original = config.defaults as NSDictionary
        for bad in [
            "[]", "invalid", #"{"type":"string"}"#, #"{"type":"object","required":["missing"]}"#,
            #"{"type":"object","additionalProperties":0}"#, #"{"type":"object","$ref":"other"}"#,
            #"{"type":"object","properties":{"x":{"type":"integer","minimum":true}}}"#,
            #"{"type":"object","properties":{"x":{"type":"string","enum":[]}}}"#,
            schema.replacingOccurrences(of: #""delay": 2"#, with: #""delay": -1"#)
        ] {
            XCTAssertThrowsError(try config.setSchema(bad), bad) { error in
                guard case SDKConfigError.invalidSchema = error else { return XCTFail("\(error)") }
            }
        }
        var nested: [String: Any] = ["type": "null"]
        for _ in 1...16 { nested = ["type": "array", "items": nested] }
        XCTAssertThrowsError(try config.setSchema(["type": "object", "properties": ["x": nested]]))
        XCTAssertEqual(config.defaults as NSDictionary, original)
        XCTAssertEqual(config.current.values as NSDictionary, original)
    }

    func testRejectsWrongTypesBoundsEnumsAndUnknownFields() throws {
        let rules = try SDKConfigSchema(data: Data(schema.utf8))
        for change in [
            #""delay":true"#, #""delay":null"#, #""delay":2.5"#, #""delay":-1"#, #""delay":11"#,
            #""enabled":1"#, #""steps":["a","z"]"#, #""steps":[false]"#, #""extra":1"#
        ] {
            let body = Data("{\"config\":{\"params\":{\(change)}}}".utf8)
            XCTAssertThrowsError(try rules.settings(from: body), change)
        }
    }

    func testNumberNullRequiredAndUnicodeStringRules() throws {
        let schema = """
        {"type":"object","properties":{
          "n":{"type":"number","minimum":0.3,"maximum":1},
          "empty":{"type":"null"},
          "name":{"type":"string","minLength":2,"maxLength":2},
          "obj":{"type":"object","required":["x"]}
        }}
        """
        let rules = try SDKConfigSchema(data: Data(schema.utf8))
        let valid = #"{"config":{"n":0.5,"empty":null,"name":"🇵🇱","obj":{"x":null}}}"#
        XCTAssertTrue(try rules.settings(from: Data(valid.utf8))["empty"] is NSNull)
        for field in [#""n":false"#, #""n":1.1"#, #""empty":0"#, #""name":"a""#, #""name":"abc""#, #""obj":{}"#] {
            XCTAssertThrowsError(try rules.settings(from: Data("{\"config\":{\(field)}}".utf8)), field)
        }
    }
}

private final class ConfigProtocol: URLProtocol {
    typealias Handler = (URLRequest) throws -> (Int, String)
    static var handler: Handler?
    static var headers: [String: String]?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let (status, body) = try XCTUnwrap(Self.handler)(request)
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url), statusCode: status, httpVersion: nil, headerFields: Self.headers
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let data = Data(body.utf8)
            for offset in stride(from: 0, to: data.count, by: 65_536) {
                client?.urlProtocol(self, didLoad: data.subdata(in: offset..<min(offset + 65_536, data.count)))
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
