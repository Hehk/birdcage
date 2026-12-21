@testable import BirdcageClient
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import Testing

@Suite(.serialized) struct ClientTests {
    @Test func syncPersistsIgnoredPagesAndRejectsReplay() async throws {
        let db = try TestDatabase()
        defer { db.remove() }
        let router = event(1, "SessionCreated", #"{"session_id":"router","kind":"Router","title":{"Some":"Inbox"}}"#)
        let large: Int64 = 9_007_199_254_740_993
        let user = event(large, "UserReceived", #"{"session_id":"router","content":"Hi 💬\n"}"#)
        let ignored = event(.max, "TurnStarted", #"{"session_id":"router","input_id":9007199254740993}"#)
        MockHTTP.script([.ok(page([router, user], more: true)), .ok(page([ignored])), .ok(page([ignored])), .ok(page([]))])
        let client = try online(db)
        #expect(try await client.sync() == .max)
        let reopened = try online(db)
        await #expect(throws: BirdcageError.invalidPage) { try await reopened.sync() }
        #expect(try await reopened.sync() == .max)
        let offline = try BirdcageClient(serverURL: TestDatabase.server, databaseURL: db.file)
        #expect(try await offline.sessions().map(\.title) == ["Inbox"])
        #expect(try await offline.messages(sessionID: "router") == [Message(eventID: large, kind: "user", content: "Hi 💬\n")])
        await #expect(throws: BirdcageError.missingToken) { try await offline.sync() }
        #expect(MockHTTP.requests.map { $0.url?.absoluteString } == [0, large, .max, .max].map {
            "https://birdcage.test/prefix/events?after=\($0)"
        })
        #expect(MockHTTP.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer test-token" })
        #expect(throws: BirdcageError.serverMismatch) {
            try BirdcageClient(serverURL: URL(string: "https://other.test/")!, databaseURL: db.file)
        }
    }

    @Test func failedPagesLeaveLastGoodPageAvailable() async throws {
        let db = try TestDatabase()
        defer { db.remove() }
        let client = try online(db)
        let ignored = event(2, "TurnStarted", #"{"session_id":"router","input_id":1}"#)
        MockHTTP.script([.ok(page([ignored], more: true)), .ok("garbage"), .status(401), .ok(page([]))])
        await #expect(throws: BirdcageError.invalidPage) { try await client.sync() }
        await #expect(throws: BirdcageError.httpStatus(401)) { try await client.sync() }
        #expect(try await client.sync() == 2)
        #expect(MockHTTP.requests.map { $0.url?.query } == ["after=0", "after=2", "after=2", "after=2"])
    }

    @Test func sendUsesRocBodyAndDoesNotRetryFailures() async throws {
        let db = try TestDatabase()
        defer { db.remove() }
        let client = try online(db)
        let text = "hello \"Birdcage\"\n💬"
        MockHTTP.script([.ok(""), .status(503), .lostConnection, .ok("")])
        try await client.send(text)
        await #expect(throws: BirdcageError.httpStatus(503)) { try await client.send(text, sessionID: "worker\\id") }
        await #expect(throws: URLError.self) { try await client.send("uncertain delivery") }
        let requests = MockHTTP.requests
        #expect(requests.count == 3)
        for request in requests {
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/prefix/message")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        }
        let bodies = try requests.map { try JSONDecoder().decode([String: String].self, from: #require($0.httpBody)) }
        #expect(bodies == [["message": text], ["message": text, "session_id": "worker\\id"], ["message": "uncertain delivery"]])
        #expect(try await client.sessions().isEmpty)
    }

    @Test func syncRejectsActorReentryWhileAllowingOfflineReads() async throws {
        let db = try TestDatabase()
        defer { db.remove() }
        let client = try online(db)
        let (started, notify) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        MockHTTP.script([.ok(page([]))], onRequest: {
            notify.yield(())
            _ = release.wait(timeout: .now() + 5)
        })
        let running = Task {
            defer { notify.finish() }
            return try await client.sync()
        }
        var iterator = started.makeAsyncIterator()
        try #require(await iterator.next() != nil)
        await #expect(throws: BirdcageError.syncInProgress) { try await client.sync() }
        #expect(try await client.sessions().isEmpty)
        release.signal()
        #expect(try await running.value == 0)
        #expect(MockHTTP.requests.count == 1)
    }

    private func online(_ db: TestDatabase) throws -> BirdcageClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockHTTP.self]
        return try BirdcageClient(serverURL: TestDatabase.server, databaseURL: db.file, apiToken: "test-token", configuration: config)
    }
}

private func event(_ id: Int64, _ kind: String, _ payload: String) -> String {
    #"{"event_id":"\#(id)","version":1,"created_at":"stamp","data":{"kind":"\#(kind)","payload":\#(payload)}}"#
}

private func page(_ items: [String], more: Bool = false) -> String {
    #"{"has_more":\#(more),"items":[\#(items.joined(separator: ","))]}"#
}

private final class MockHTTP: URLProtocol {
    enum Response: Sendable {
        case ok(String), status(Int), lostConnection
    }

    private struct Script: Sendable {
        var replies: [Response] = []
        var requests: [URLRequest] = []
        var onRequest: (@Sendable () -> Void)?
    }

    private static let state = Mutex(Script())
    static var requests: [URLRequest] { state.withLock { $0.requests } }

    static func script(_ replies: [Response], onRequest: (@Sendable () -> Void)? = nil) {
        state.withLock { $0 = Script(replies: replies, onRequest: onRequest) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let (reply, onRequest) = Self.state.withLock {
            $0.requests.append(request)
            return ($0.replies.isEmpty ? .status(500) : $0.replies.removeFirst(), $0.onRequest)
        }
        onRequest?()
        switch reply {
        case .ok(let body): respond(200, body)
        case .status(let code): respond(code, "")
        case .lostConnection: client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        }
    }

    private func respond(_ status: Int, _ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
