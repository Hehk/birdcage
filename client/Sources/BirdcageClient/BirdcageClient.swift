import CBirdcage
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct Session: Encodable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let title: String
}

public struct Message: Encodable, Equatable, Sendable {
    public let eventID: Int64
    public let kind: String
    public let content: String
}

public enum BirdcageError: LocalizedError, Equatable {
    case invalidServerURL, missingToken, invalidResponse, invalidPage, bridgeFailure
    case serverMismatch, syncInProgress, staleCursor
    case httpStatus(Int), database(String)

    public var errorDescription: String? {
        switch self {
        case .invalidServerURL: "Expected an HTTP(S) Birdcage server URL without credentials, query, or fragment"
        case .missingToken: "Set BIRDCAGE_API_TOKEN to a valid bearer token"
        case .invalidResponse: "Expected an HTTP response from Birdcage"
        case .invalidPage: "Invalid Birdcage event page"
        case .bridgeFailure: "Birdcage could not build the request"
        case .serverMismatch: "This cache belongs to a different Birdcage server"
        case .syncInProgress: "A sync is already in progress"
        case .staleCursor: "Another sync advanced the cache cursor"
        case .httpStatus(let status): "Birdcage returned HTTP \(status)"
        case .database(let detail): "Birdcage cache: \(detail)"
        }
    }
}

public actor BirdcageClient {
    private let server: URL
    private let token: String?
    private let configuration: URLSessionConfiguration
    private let cache: Cache
    private var syncing = false

    public init(serverURL: URL, databaseURL: URL, apiToken: String? = nil) throws {
        try self.init(serverURL: serverURL, databaseURL: databaseURL, apiToken: apiToken, configuration: .ephemeral)
    }

    init(serverURL: URL, databaseURL: URL, apiToken: String?, configuration: URLSessionConfiguration) throws {
        guard var parts = URLComponents(url: serverURL, resolvingAgainstBaseURL: true),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { throw BirdcageError.invalidServerURL }
        parts.scheme = scheme
        parts.host = host.lowercased()
        if (scheme == "http" && parts.port == 80) || (scheme == "https" && parts.port == 443) { parts.port = nil }
        if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
        guard let server = parts.url else { throw BirdcageError.invalidServerURL }
        self.server = server
        self.token = apiToken
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        self.configuration = configuration
        cache = try Cache(url: databaseURL, server: server.absoluteString)
    }

    @discardableResult
    public func sync() async throws -> Int64 {
        guard !syncing else { throw BirdcageError.syncInProgress }
        syncing = true
        defer { syncing = false }
        let http = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { http.finishTasksAndInvalidate() }
        var cursor = try cache.cursor()
        while true {
            let path = String(decoding: owned(bc_events_path(cursor)), as: UTF8.self)
            guard path.hasPrefix("/") else { throw BirdcageError.bridgeFailure }
            let raw = try await request(http, path: String(path.dropFirst()))
            let decoded = raw.withUnsafeBytes { owned(bc_page(cursor, borrowed($0))) }
            guard let page = try? JSONDecoder().decode(Page.self, from: decoded) else {
                throw BirdcageError.invalidPage
            }
            try Task.checkCancellation()
            try cache.apply(page, after: cursor)
            cursor = page.cursor
            if !page.has_more { return cursor }
        }
    }

    public func send(_ message: String, sessionID: String? = nil) async throws {
        let body = withBytes(message) { text in
            withBytes(sessionID ?? "") { session in owned(bc_message_body(text, session)) }
        }
        guard !body.isEmpty else { throw BirdcageError.bridgeFailure }
        // Use a fresh connection for this non-idempotent request, and never follow redirects.
        let http = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { http.finishTasksAndInvalidate() }
        _ = try await request(http, path: "message", body: body)
    }

    public func sessions() throws -> [Session] { try cache.sessions() }
    public func messages(sessionID: String) throws -> [Message] { try cache.messages(sessionID: sessionID) }

    private func request(_ http: URLSession, path: String, body: Data? = nil) async throws -> Data {
        guard let token, !token.isEmpty, !token.utf8.contains(where: { $0 < 32 || $0 == 127 }) else {
            throw BirdcageError.missingToken
        }
        guard let url = URL(string: path, relativeTo: server) else { throw BirdcageError.bridgeFailure }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw BirdcageError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else { throw BirdcageError.httpStatus(response.statusCode) }
        return data
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private func borrowed(_ bytes: UnsafeRawBufferPointer) -> BCBytes {
    BCBytes(data: bytes.bindMemory(to: UInt8.self).baseAddress, len: bytes.count)
}

private func withBytes<T>(_ text: String, _ use: (BCBytes) -> T) -> T {
    Data(text.utf8).withUnsafeBytes { use(borrowed($0)) }
}

private func owned(_ bytes: BCBytes) -> Data {
    defer { bc_free(bytes) }
    guard bytes.len > 0, let data = bytes.data else { return Data() }
    return Data(bytes: data, count: bytes.len)
}

struct Page: Decodable {
    struct Change: Decodable {
        enum Kind: String, Decodable {
            case router, worker, title, rename, delete, user, assistant, instruction
        }

        let kind: Kind
        let event_id: Int64
        let session_id: String
        let value: String
    }

    let cursor: Int64
    let has_more: Bool
    let changes: [Change]
}
