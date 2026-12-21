import CBirdcage
import Foundation

public struct BirdcageClient: Sendable {
    /// Correlates effects and results within a single client. Don't share results between clients.
    public typealias RequestID = UInt64

    public enum Action: Sendable {
        case sync
        case send(String, sessionID: String? = nil)
        case httpResult(id: RequestID, HTTPResult)
        case applyResult(id: RequestID, success: Bool)
    }

    public enum HTTPResult: Sendable {
        case response(status: Int, body: Data = Data())
        /// No HTTP response was received.
        case failure
    }

    public enum Effect: Equatable, Sendable {
        case get(id: RequestID, path: String)
        /// POST a JSON body. Do not retry automatically.
        case post(id: RequestID, path: String, body: Data)
        /// Apply the changes and save the proposed cursor together before reporting success.
        case apply(id: RequestID, page: Page)
        case synced(cursor: Int64)
        case sent
        case failed(Failure)
    }

    public enum Failure: Error, Equatable, Sendable {
        case busy, bridgeFailure, invalidPage, transportFailure, applyFailure
        case httpStatus(Int)
    }

    public struct Page: Decodable, Equatable, Sendable {
        public let cursor: Int64
        public let hasMore: Bool
        public let changes: [Change]

        private enum CodingKeys: String, CodingKey {
            case cursor, changes
            case hasMore = "has_more"
        }
    }

    public struct Change: Decodable, Equatable, Sendable {
        public enum Kind: String, Decodable, Sendable {
            case router, worker, title, rename, delete, user, assistant, instruction
        }

        public let kind: Kind
        public let eventID: Int64
        public let sessionID: String
        public let value: String

        private enum CodingKeys: String, CodingKey {
            case kind, value
            case eventID = "event_id"
            case sessionID = "session_id"
        }
    }

    private enum Phase: Equatable {
        case idle, fetching, sending
        case applying(cursor: Int64, hasMore: Bool)
    }

    /// The last acknowledged cursor, not a pending page's proposed cursor.
    public private(set) var cursor: Int64
    private var phase: Phase = .idle
    private var requestID: RequestID = 0

    public init(cursor: Int64 = 0) {
        self.cursor = cursor
    }

    /// Returns nil for a stale or out-of-order result. A busy failure leaves the current operation intact.
    public mutating func handle(_ action: Action) -> Effect? {
        switch (action, phase) {
        case (.sync, .idle):
            return fetch()
        case (.send(let text, let sessionID), .idle):
            let body = withBytes(Data(text.utf8)) { text in
                withBytes(Data((sessionID ?? "").utf8)) { session in owned(bc_message_body(text, session)) }
            }
            guard !body.isEmpty else { return .failed(.bridgeFailure) }
            requestID += 1
            phase = .sending
            return .post(id: requestID, path: "/message", body: body)
        case (.sync, _), (.send, _):
            return .failed(.busy)
        case (.httpResult(let id, let result), .fetching), (.httpResult(let id, let result), .sending):
            guard id == requestID else { return nil }
            let isSend = phase == .sending
            phase = .idle
            guard case .response(let status, let body) = result else { return .failed(.transportFailure) }
            guard (200..<300).contains(status) else { return .failed(.httpStatus(status)) }
            if isSend { return .sent }

            let projected = withBytes(body) { owned(bc_page(cursor, $0)) }
            guard let page = try? JSONDecoder().decode(Page.self, from: projected) else {
                return .failed(.invalidPage)
            }
            guard page.cursor != cursor else { return .synced(cursor: cursor) }
            phase = .applying(cursor: page.cursor, hasMore: page.hasMore)
            return .apply(id: id, page: page)
        case (.applyResult(let id, let success), .applying(let proposed, let hasMore)):
            guard id == requestID else { return nil }
            phase = .idle
            guard success else { return .failed(.applyFailure) }
            cursor = proposed
            return hasMore ? fetch() : .synced(cursor: cursor)
        default:
            return nil
        }
    }

    private mutating func fetch() -> Effect {
        let path = String(decoding: owned(bc_events_path(cursor)), as: UTF8.self)
        guard path.hasPrefix("/") else { return .failed(.bridgeFailure) }
        requestID += 1
        phase = .fetching
        return .get(id: requestID, path: path)
    }
}

private func withBytes<T>(_ data: Data, _ use: (BCBytes) -> T) -> T {
    data.withUnsafeBytes { bytes in
        use(BCBytes(data: bytes.bindMemory(to: UInt8.self).baseAddress, len: bytes.count))
    }
}

private func owned(_ bytes: BCBytes) -> Data {
    defer { bc_free(bytes) }
    guard bytes.len > 0, let data = bytes.data else { return Data() }
    return Data(bytes: data, count: bytes.len)
}
