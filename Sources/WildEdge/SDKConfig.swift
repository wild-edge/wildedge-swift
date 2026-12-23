import Foundation

// Keep existing third-party WildEdgeClient conformances source compatible. Each
// client without its own config gets independent defaults for its lifetime.
private enum OfflineConfigs {
    static let lock = NSLock()
    static let stores = NSMapTable<AnyObject, SDKConfig>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )
}

public extension WildEdge {
    /// Fetch settings for the shared client, falling back to bundled defaults.
    static func getConfig() async -> [String: Any] {
        await shared.getConfig()
    }

    /// Return the settings and whether this request received a valid remote config.
    static func getConfigWithStatus() async -> ([String: Any], Bool) {
        await shared.getConfigWithStatus()
    }
}

public extension WildEdgeClient {
    // Keep the client on the caller's actor in Swift 6. Only the thread-safe
    // SDKConfig store needs to cross isolation for the network request.
    #if compiler(>=6.0)
    /// Fetch settings once. A failed request returns the complete bundled defaults.
    func getConfig(isolation: isolated (any Actor)? = #isolation) async -> [String: Any] {
        await config.refresh().values
    }

    /// Return values and validity from the same refresh, even if another fetch starts.
    func getConfigWithStatus(isolation: isolated (any Actor)? = #isolation) async -> ([String: Any], Bool) {
        let result = await config.refresh()
        return (result.values, result.error == nil)
    }
    #else
    /// Fetch settings once. A failed request returns the complete bundled defaults.
    func getConfig() async -> [String: Any] {
        await config.refresh().values
    }

    /// Return values and validity from the same refresh, even if another fetch starts.
    func getConfigWithStatus() async -> ([String: Any], Bool) {
        let result = await config.refresh()
        return (result.values, result.error == nil)
    }
    #endif

    var config: SDKConfig {
        OfflineConfigs.lock.withLock {
            if let existing = OfflineConfigs.stores.object(forKey: self) { return existing }
            let store = SDKConfig()
            OfflineConfigs.stores.setObject(store, forKey: self)
            return store
        }
    }
}

public enum SDKConfigError: LocalizedError, Equatable {
    case invalidSchema(String)
    case unavailable
    case network(URLError.Code)
    case httpStatus(Int)
    case invalidResponse
    case responseTooLarge
    case responseTooDeep
    case validation(String)
    case superseded

    public var errorDescription: String? {
        switch self {
        case .invalidSchema(let reason): return "Invalid SDK config schema. \(reason)"
        case .unavailable: return "SDK Configs require an active HTTP(S) client with a project UUID."
        case .network(let code): return URLError(code).localizedDescription
        case .httpStatus(let code): return "SDK config request returned HTTP \(code)."
        case .invalidResponse: return "Expected a JSON response containing a config object."
        case .responseTooLarge: return "SDK config response exceeds 1 MiB."
        case .responseTooDeep: return "SDK config response exceeds 64 levels of nesting."
        case .validation(let reason): return reason
        case .superseded: return "A newer refresh or schema replaced this request."
        }
    }

    // Validation paths can include arbitrary keys supplied by the server.
    fileprivate var warning: String {
        let reason: String
        switch self {
        case .validation: reason = "The response does not match the bundled schema."
        case .network(let code): reason = "Network error \(code.rawValue)."
        default: reason = localizedDescription
        }
        return "Warning: SDK config refresh failed. \(reason) Using bundled defaults."
    }
}

/// Values are immutable JSON trees created by the SDK, including NSNull for explicit nulls.
public struct SDKConfigSnapshot: @unchecked Sendable {
    public let values: [String: Any]
    public let error: SDKConfigError?
}

/// Per-client settings. The lock protects schema changes and publication, never network I/O.
public final class SDKConfig: @unchecked Sendable {
    private let lock = NSLock()
    private var schema = SDKConfigSchema()
    private var snapshot = SDKConfigSnapshot(values: [:], error: nil)
    private var generation = 0
    private var endpoint: URL?
    private let configuration: URLSessionConfiguration
    private let logger: (String) -> Void

    /// An offline configuration store, also useful for custom clients.
    public convenience init() {
        self.init(endpoint: nil)
    }

    internal init(
        endpoint: URL?,
        configuration: URLSessionConfiguration = .ephemeral,
        logger: @escaping (String) -> Void = { _ in }
    ) {
        self.endpoint = endpoint
        self.logger = logger
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 5
        self.configuration = configuration
    }

    /// Synchronous reads never start a request.
    public var current: SDKConfigSnapshot { lock.withLock { snapshot } }
    public var defaults: [String: Any] { lock.withLock { schema.defaults } }

    /// Validate before replacing the previous schema and resetting to the new defaults.
    public func setSchema(_ data: Data) throws {
        let next = try SDKConfigSchema(data: data)
        lock.withLock {
            generation += 1
            schema = next
            snapshot = SDKConfigSnapshot(values: next.defaults, error: nil)
        }
    }

    public func setSchema(_ json: String) throws {
        try setSchema(Data(json.utf8))
    }

    public func setSchema(_ object: [String: Any]) throws {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else {
            throw SDKConfigError.invalidSchema("Expected a JSON object")
        }
        try setSchema(data)
    }

    internal func close() {
        lock.withLock {
            generation += 1
            endpoint = nil
            snapshot = SDKConfigSnapshot(values: schema.defaults, error: .unavailable)
        }
    }

    /// Fetch once. Any failure replaces all remote values with the bundled defaults.
    @discardableResult
    internal func refresh() async -> SDKConfigSnapshot {
        let (id, url, rules) = lock.withLock {
            generation += 1
            return (generation, endpoint, schema)
        }

        let result: SDKConfigSnapshot
        do {
            guard let url else { throw SDKConfigError.unavailable }
            let data = try await fetch(url)
            let values = try rules.settings(from: data)
            result = SDKConfigSnapshot(values: values, error: nil)
        } catch {
            let failure = error as? SDKConfigError ?? .network((error as? URLError)?.code ?? .unknown)
            result = SDKConfigSnapshot(values: rules.defaults, error: failure)
        }

        let published = lock.withLock {
            guard generation == id else {
                return SDKConfigSnapshot(values: schema.defaults, error: .superseded)
            }
            snapshot = result
            return result
        }
        if let error = published.error, error != .superseded {
            logger(error.warning)
        }
        return published
    }

    private func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue(Config.sdkVersion, forHTTPHeaderField: "User-Agent")
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = ConfigDownload(continuation: continuation)
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            session.dataTask(with: request).resume()
        }
    }
}

/// One task per session. URLSession serializes delegate callbacks on its default queue.
private final class ConfigDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maxBytes = 1_048_576
    private let continuation: CheckedContinuation<Data, Error>
    private var data = Data()
    private var failure: SDKConfigError?

    init(continuation: CheckedContinuation<Data, Error>) {
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            if !(200..<300).contains(http.statusCode) {
                failure = .httpStatus(http.statusCode)
            } else if http.expectedContentLength > Self.maxBytes {
                failure = .responseTooLarge
            }
        } else {
            failure = .invalidResponse
        }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        // Content-Length can be missing or smaller than the decompressed body.
        guard failure == nil else { return }
        guard chunk.count <= Self.maxBytes - data.count else {
            failure = .responseTooLarge
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Resume only here, including when a delegate callback above cancelled the task.
        session.finishTasksAndInvalidate()
        if let failure {
            continuation.resume(throwing: failure)
        } else if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(returning: data)
        }
    }
}
