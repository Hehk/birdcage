@testable import BirdcageClient
import Foundation
import Testing

@Test func pageRollsBackRowsAndCursorAfterWriteFailure() throws {
    let db = try TestDatabase()
    defer { db.remove() }
    let cache = try db.open()
    try cache.apply(Page(cursor: 1, has_more: true, changes: [change(.router, 1, "r", "Inbox")]), after: 0)
    let failed = Page(cursor: 4, has_more: false, changes: [
        change(.worker, 2, "w", "New"), change(.user, 3, "w", "Hello"), change(.user, 4, "missing", "Orphan"),
    ])
    #expect(throws: BirdcageError.self) { try cache.apply(failed, after: 1) }
    let reopened = try db.open()
    #expect(try reopened.cursor() == 1)
    #expect(try reopened.sessions() == [Session(id: "r", kind: "router", title: "Inbox")])
    #expect(try reopened.messages(sessionID: "w").isEmpty)
    try reopened.apply(Page(cursor: 4, has_more: false, changes: Array(failed.changes.prefix(2))), after: 1)
    #expect(try cache.messages(sessionID: "w") == [Message(eventID: 3, kind: "user", content: "Hello")])
}

@Test func titlesMessagesDeletionAndStaleReplay() throws {
    let db = try TestDatabase()
    defer { db.remove() }
    let cache = try db.open()
    let concurrent = try db.open()
    let first: Int64 = 9_007_199_254_740_993
    let body = "A\u{0}B 💬\n'"
    let initial = Page(cursor: first + 4, has_more: true, changes: [
        change(.worker, first, "w", "Given"), change(.title, first + 1, "w", "Auto"),
        change(.instruction, first + 2, "w", body), change(.assistant, first + 3, "w", "Done"),
    ])
    try cache.apply(initial, after: 0)
    #expect(throws: BirdcageError.staleCursor) { try concurrent.apply(initial, after: 0) }
    #expect(throws: BirdcageError.staleCursor) {
        try concurrent.apply(Page(cursor: first, has_more: false, changes: []), after: 0)
    }
    #expect(try concurrent.cursor() == first + 4)
    #expect(try concurrent.sessions() == [Session(id: "w", kind: "worker", title: "Given")])
    #expect(try concurrent.messages(sessionID: "w") == [
        Message(eventID: first + 2, kind: "instruction", content: body),
        Message(eventID: first + 3, kind: "assistant", content: "Done"),
    ])
    try cache.apply(Page(cursor: first + 5, has_more: true, changes: [change(.rename, first + 5, "w", "Manual")]), after: first + 4)
    #expect(try cache.sessions().map(\.title) == ["Manual"])
    try cache.apply(Page(cursor: first + 6, has_more: true, changes: [change(.rename, first + 6, "w", "")]), after: first + 5)
    #expect(try cache.sessions().map(\.title) == ["Auto"])
    try cache.apply(Page(cursor: .max, has_more: false, changes: [change(.delete, .max, "w", "")]), after: first + 6)
    #expect(try concurrent.cursor() == .max)
    #expect(try concurrent.sessions().isEmpty)
    #expect(try concurrent.messages(sessionID: "w").isEmpty)
}

private func change(_ kind: Page.Change.Kind, _ id: Int64, _ session: String, _ value: String) -> Page.Change {
    Page.Change(kind: kind, event_id: id, session_id: session, value: value)
}

struct TestDatabase {
    let directory: URL
    static let server = URL(string: "https://birdcage.test/prefix/")!
    var file: URL { directory.appendingPathComponent("cache.sqlite3") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func open() throws -> Cache { try Cache(url: file, server: Self.server.absoluteString) }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
