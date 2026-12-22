import CBirdcage
import Foundation

public struct BirdcageClient: Sendable {
    /// Correlates effects and results within a single client. Don't share results between clients.
    public typealias RequestID = UInt64

    public enum Action: Sendable {
        case sync
        /// Use nil or "router" to route a message. A worker target requires nonblank text.
        /// Supply a UUID to reconcile applied changes and reuse it only to retry the same message and target.
        case send(String, sessionID: String? = nil, clientMessageID: UUID? = nil)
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
        case busy, invalidSubmission, bridgeFailure, invalidPage, transportFailure, applyFailure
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
            case turnFailed = "turn_failed"
        }

        public enum AssistantPhase: String, Decodable, Sendable {
            case commentary, unspecified
            case finalAnswer = "final_answer"
        }

        public let kind: Kind
        public let eventID: Int64
        public let sessionID: String
        /// For .turnFailed, this is the diagnostic detail.
        public let value: String
        /// Correlates with a send. Multiple events may carry the same UUID.
        public let clientMessageID: UUID?
        public let destinationSessionID: String?
        public let sourceEventID: Int64?
        public let summary: String?
        /// Nil for non-assistant changes; .unspecified is an assistant phase.
        public let phase: AssistantPhase?

        private enum CodingKeys: String, CodingKey {
            case kind, value, summary, phase
            case eventID = "event_id"
            case sessionID = "session_id"
            case clientMessageID = "client_message_id"
            case destinationSessionID = "destination_session_id"
            case sourceEventID = "source_event_id"
        }
    }

    private enum SyncPhase {
        case fetching(RequestID)
        case applying(RequestID, cursor: Int64, hasMore: Bool)
    }

    /// The last acknowledged cursor, not a pending page's proposed cursor.
    public private(set) var cursor: Int64
    private var syncPhase: SyncPhase?
    private var sendID: RequestID?
    private var requestID: RequestID = 0

    public init(cursor: Int64 = 0) {
        self.cursor = cursor
    }

    /// One sync and one send may overlap. Duplicate actions of the same kind fail as busy.
    /// Returns nil for a stale or out-of-order result.
    public mutating func handle(_ action: Action) -> Effect? {
        switch action {
        case .sync:
            guard syncPhase == nil else { return .failed(.busy) }
            return fetch()
        case .send(let text, let sessionID, let clientMessageID):
            guard sendID == nil else { return .failed(.busy) }
            guard sessionID != "" else { return .failed(.invalidSubmission) }
            let body = withBytes(Data(text.utf8)) { text in
                withBytes(Data((sessionID ?? "").utf8)) { session in
                    withBytes(Data((clientMessageID?.uuidString ?? "").utf8)) { id in
                        owned(bc_message_body(text, session, id))
                    }
                }
            }
            guard !body.isEmpty else { return .failed(.bridgeFailure) }
            guard body != Data("null".utf8) else { return .failed(.invalidSubmission) }
            let id = nextRequestID()
            sendID = id
            return .post(id: id, path: "/message", body: body)
        case .httpResult(let id, let result):
            let isSend = id == sendID
            if isSend {
                sendID = nil
            } else if case .fetching(id) = syncPhase {
                syncPhase = nil
            } else {
                return nil
            }
            guard case .response(let status, let body) = result else { return .failed(.transportFailure) }
            guard (200..<300).contains(status) else { return .failed(.httpStatus(status)) }
            if isSend { return .sent }

            let projected = withBytes(body) { owned(bc_page(cursor, $0)) }
            guard let page = try? JSONDecoder().decode(Page.self, from: projected) else {
                return .failed(.invalidPage)
            }
            guard page.cursor != cursor else { return .synced(cursor: cursor) }
            syncPhase = .applying(id, cursor: page.cursor, hasMore: page.hasMore)
            return .apply(id: id, page: page)
        case .applyResult(let id, let success):
            guard case .applying(id, let proposed, let hasMore) = syncPhase else { return nil }
            syncPhase = nil
            guard success else { return .failed(.applyFailure) }
            cursor = proposed
            return hasMore ? fetch() : .synced(cursor: cursor)
        }
    }

    private mutating func nextRequestID() -> RequestID {
        requestID += 1
        return requestID
    }

    private mutating func fetch() -> Effect {
        let path = String(decoding: owned(bc_events_path(cursor)), as: UTF8.self)
        guard path.hasPrefix("/") else { return .failed(.bridgeFailure) }
        let id = nextRequestID()
        syncPhase = .fetching(id)
        return .get(id: id, path: path)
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
