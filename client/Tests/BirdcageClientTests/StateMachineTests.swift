import BirdcageClient
import Foundation
import Testing

@Suite struct StateMachineTests {
    @Test func syncWaitsForApplyEvenForInternalOnlyPages() throws {
        let large: Int64 = 9_007_199_254_740_993
        var client = Client(cursor: large - 1)
        let first = try get(client.handle(.sync))
        #expect(first.path == "/events?after=\(large - 1)")
        #expect(client.handle(.applyResult(id: first.id, success: true)) == nil)
        let router = event(large, "SessionCreated", #"{"session_id":"router","kind":"Router","title":{"Some":"Inbox"}}"#)
        let user = event(large + 1, "UserReceived", #"{"session_id":"router","content":"Hi 💬\n"}"#)
        let response = reply(first.id, page([router, user], more: true))
        let batch = try apply(client.handle(response), id: first.id)
        #expect(batch.cursor == large + 1)
        #expect(batch.changes.map(\.kind) == [.router, .user])
        #expect(batch.changes.map(\.eventID) == [large, large + 1])
        #expect(batch.changes.map(\.sessionID) == ["router", "router"])
        #expect(batch.changes.map(\.value) == ["Inbox", "Hi 💬\n"])
        #expect(client.cursor == large - 1)
        #expect(client.handle(.send("busy")) == .failed(.busy))
        #expect(client.handle(response) == nil)

        let next = try get(client.handle(.applyResult(id: first.id, success: true)))
        #expect(next.id != first.id)
        #expect(next.path == "/events?after=\(large + 1)")
        #expect(client.cursor == large + 1)
        #expect(client.handle(reply(first.id, page([]))) == nil)
        let internalEvent = event(.max, "TurnStarted", #"{"session_id":"router","input_id":9007199254740993}"#)
        let internalBatch = try apply(client.handle(reply(next.id, page([internalEvent]))), id: next.id)
        #expect(internalBatch.changes.isEmpty)
        #expect(internalBatch.cursor == .max)
        #expect(client.handle(.applyResult(id: first.id, success: true)) == nil)
        #expect(client.cursor == large + 1)
        #expect(client.handle(.applyResult(id: next.id, success: true)) == .synced(cursor: .max))
        #expect(client.cursor == .max)

        let caughtUp = try get(client.handle(.sync))
        #expect(caughtUp.path == "/events?after=\(Int64.max)")
        #expect(client.handle(reply(caughtUp.id, page([]))) == .synced(cursor: .max))
    }

    @Test func failedApplyAndInvalidPagesCanBeRetriedFromLastAcknowledgement() throws {
        var client = Client()
        let first = try get(client.handle(.sync))
        #expect(first.path == "/events?after=0")
        let deleted = event(2, "SessionDeleted", #"{"session_id":"worker"}"#)
        _ = try apply(client.handle(reply(first.id, page([deleted], more: true))), id: first.id)
        let next = try get(client.handle(.applyResult(id: first.id, success: true)))
        let rename = event(3, "SessionRenamed", #"{"session_id":"router","title":{"Some":"New"}}"#)
        _ = try apply(client.handle(reply(next.id, page([rename], more: true))), id: next.id)
        #expect(client.handle(.applyResult(id: next.id, success: false)) == .failed(.applyFailure))
        #expect(client.cursor == 2)

        for invalid in [page([deleted]), "not JSON", page([], more: true)] {
            let retry = try get(client.handle(.sync))
            #expect(retry.path == "/events?after=2")
            #expect(client.handle(reply(retry.id, invalid)) == .failed(.invalidPage))
            #expect(client.cursor == 2)
        }
        let forbidden = try get(client.handle(.sync))
        #expect(client.handle(.httpResult(id: forbidden.id, .response(status: 403))) == .failed(.httpStatus(403)))
        let disconnected = try get(client.handle(.sync))
        #expect(client.handle(.httpResult(id: disconnected.id, .failure)) == .failed(.transportFailure))
        #expect(client.cursor == 2)

        let retry = try get(client.handle(.sync))
        #expect(retry.path == "/events?after=2")
        _ = try apply(client.handle(reply(retry.id, page([rename]))), id: retry.id)
        #expect(client.handle(.applyResult(id: retry.id, success: true)) == .synced(cursor: 3))
        #expect(client.cursor == 3)
    }

    @Test func sendUsesRocJSONAndReportsSuccessOrFailureWithoutRetrying() throws {
        var client = Client(cursor: 7)
        let text = "hello \"Birdcage\"\n💬"
        let first = try post(client.handle(.send(text)))
        #expect(first.path == "/message")
        #expect(first.body == ["message": text])
        #expect(client.handle(.send("busy")) == .failed(.busy))
        #expect(client.handle(.sync) == .failed(.busy))
        #expect(client.handle(.httpResult(id: first.id, .response(status: 204))) == .sent)

        let direct = try post(client.handle(.send(text, sessionID: "worker\\id")))
        #expect(direct.path == "/message")
        #expect(direct.body == ["message": text, "session_id": "worker\\id"])
        #expect(direct.id != first.id)
        #expect(client.handle(.httpResult(id: first.id, .failure)) == nil)
        #expect(client.handle(.httpResult(id: direct.id, .response(status: 503))) == .failed(.httpStatus(503)))
        let lost = try post(client.handle(.send("uncertain delivery")))
        #expect(client.handle(.httpResult(id: lost.id, .failure)) == .failed(.transportFailure))
        #expect(client.handle(.httpResult(id: lost.id, .response(status: 200))) == nil)
        #expect(client.cursor == 7)
        #expect(try get(client.handle(.sync)).path == "/events?after=7")
    }

    @Test func copiesAdvanceIndependentlyWithDeterministicIDs() throws {
        var client = Client()
        var copy = client
        let start = client.handle(.sync)
        #expect(copy.handle(.sync) == start)
        let request = try get(start)
        let deleted = event(1, "SessionDeleted", #"{"session_id":"worker"}"#)
        _ = try apply(client.handle(reply(request.id, page([deleted]))), id: request.id)
        #expect(client.handle(.applyResult(id: request.id, success: true)) == .synced(cursor: 1))
        #expect(copy.handle(reply(request.id, page([]))) == .synced(cursor: 0))
        #expect(copy.cursor == 0)
    }
}

private typealias Client = BirdcageClient
private struct UnexpectedEffect: Error { let effect: Client.Effect? }

private func get(_ effect: Client.Effect?) throws -> (id: Client.RequestID, path: String) {
    guard case .get(let id, let path) = effect else { throw UnexpectedEffect(effect: effect) }
    return (id, path)
}

private func apply(_ effect: Client.Effect?, id: Client.RequestID) throws -> Client.Page {
    guard case .apply(id, let page) = effect else { throw UnexpectedEffect(effect: effect) }
    return page
}

private func post(_ effect: Client.Effect?) throws -> (id: Client.RequestID, path: String, body: [String: String]) {
    guard case .post(let id, let path, let body) = effect else { throw UnexpectedEffect(effect: effect) }
    return (id, path, try JSONDecoder().decode([String: String].self, from: body))
}

private func reply(_ id: Client.RequestID, _ body: String) -> Client.Action {
    .httpResult(id: id, .response(status: 200, body: Data(body.utf8)))
}

private func event(_ id: Int64, _ kind: String, _ payload: String) -> String {
    #"{"event_id":"\#(id)","version":1,"created_at":"stamp","data":{"kind":"\#(kind)","payload":\#(payload)}}"#
}

private func page(_ items: [String], more: Bool = false) -> String {
    #"{"has_more":\#(more),"items":[\#(items.joined(separator: ","))]}"#
}
