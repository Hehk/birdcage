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
        #expect(batch.changes.allSatisfy { $0.clientMessageID == nil })
        #expect(client.cursor == large - 1)
        #expect(client.handle(.sync) == .failed(.busy))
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
        let first = try post(client.handle(.send(text, sessionID: "router")))
        #expect(first.path == "/message")
        #expect(first.body == ["message": text])
        #expect(client.handle(.send("busy")) == .failed(.busy))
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

    @Test(arguments: ["", " \t\r\n", "\u{00A0}\u{2003}\u{3000}"])
    func rejectsBlankExplicitSessionIDs(sessionID: String) throws {
        var client = Client()
        #expect(client.handle(.send("hello", sessionID: sessionID)) == .failed(.invalidSubmission))
        #expect(try post(client.handle(.send("hello"))).body == ["message": "hello"])
    }

    @Test(arguments: ["", " \t\r\n", "\u{00A0}\u{2003}\u{3000}"])
    func rejectsOnlyWorkerSendsWithBlankText(text: String) throws {
        var client = Client()
        #expect(client.handle(.send(text, sessionID: "worker")) == .failed(.invalidSubmission))
        let routed = try post(client.handle(.send(text, sessionID: "router", clientMessageID: messageID)))
        #expect(routed.body == ["message": text, "client_message_id": wireMessageID])
        #expect(client.handle(.httpResult(id: routed.id, .response(status: 204))) == .sent)

        let nonblank = "\u{00A0}hello\u{3000}"
        let direct = try post(client.handle(.send(nonblank, sessionID: "worker")))
        #expect(direct.body == ["message": nonblank, "session_id": "worker"])
    }

    @Test func syncReconcilesRoutedMessageBeforePostCompletes() throws {
        var client = Client()
        let fetch = try get(client.handle(.sync))
        let send = try post(client.handle(.send("hello", clientMessageID: messageID)))
        #expect(send.body == ["message": "hello", "client_message_id": wireMessageID])
        #expect(fetch.id != send.id)
        #expect(client.handle(.sync) == .failed(.busy))
        #expect(client.handle(.send("busy")) == .failed(.busy))

        let routed = event(4, "UserReceived", #"{"session_id":"router","content":"hello","client_message_id":"\#(wireMessageID)"}"#)
        let batch = try apply(client.handle(reply(fetch.id, page([routed], more: true))), id: fetch.id)
        #expect(batch.changes.map(\.kind) == [.user])
        #expect(batch.changes.map(\.eventID) == [4])
        #expect(batch.changes.map(\.clientMessageID) == [messageID])
        #expect(client.handle(.applyResult(id: send.id, success: true)) == nil)
        #expect(client.cursor == 0)
        let next = try get(client.handle(.applyResult(id: fetch.id, success: true)))
        #expect(next.path == "/events?after=4")
        #expect(next.id != send.id)
        #expect(client.handle(reply(fetch.id, page([]))) == nil)
        #expect(client.handle(.httpResult(id: next.id, .failure)) == .failed(.transportFailure))
        #expect(client.handle(.send("busy")) == .failed(.busy))
        #expect(client.handle(.httpResult(id: send.id, .response(status: 204))) == .sent)
        #expect(client.cursor == 4)
    }

    @Test func postCompletesBeforeSyncReconcilesBothDirectEvents() throws {
        var client = Client()
        let send = try post(client.handle(.send("continue", sessionID: "worker", clientMessageID: messageID)))
        #expect(send.body == ["message": "continue", "session_id": "worker", "client_message_id": wireMessageID])
        let fetch = try get(client.handle(.sync))
        #expect(client.handle(.httpResult(id: send.id, .response(status: 204))) == .sent)
        #expect(client.handle(.httpResult(id: send.id, .failure)) == nil)
        #expect(client.cursor == 0)

        let legacy = event(7, "UserReceived", #"{"session_id":"router","content":"old message"}"#)
        let direct = event(8, "DirectSubmitted", #"{"session_id":"router","to":"worker","content":"continue","client_message_id":"\#(wireMessageID)"}"#)
        let instruction = event(9, "InstructionReceived", #"{"session_id":"worker","source":8,"content":"continue","client_message_id":"\#(wireMessageID)"}"#)
        let batch = try apply(client.handle(reply(fetch.id, page([legacy, direct, instruction]))), id: fetch.id)
        #expect(batch.changes.map(\.kind) == [.user, .user, .instruction])
        #expect(batch.changes.map(\.sessionID) == ["router", "router", "worker"])
        #expect(batch.changes.map(\.eventID) == [7, 8, 9])
        #expect(batch.changes.map(\.clientMessageID) == [nil, messageID, messageID])
        #expect(batch.changes.map(\.destinationSessionID) == [nil, "worker", nil])
        #expect(batch.changes.map(\.sourceEventID) == [nil, nil, 8])
        #expect(client.handle(.applyResult(id: fetch.id, success: true)) == .synced(cursor: 9))
    }

    @Test func directDeliveryKeepsItsLinkWithoutAClientMessageID() throws {
        let source: Int64 = 9_007_199_254_740_993
        var client = Client(cursor: source - 1)
        let fetch = try get(client.handle(.sync))
        let submitted = event(source, "DirectSubmitted", #"{"session_id":"router","to":"worker","content":"continue"}"#)
        let received = event(source + 1, "InstructionReceived", #"{"session_id":"worker","source":\#(source),"content":"continue"}"#)
        let batch = try apply(client.handle(reply(fetch.id, page([submitted, received]))), id: fetch.id)
        #expect(batch.changes.map(\.kind) == [.user, .instruction])
        #expect(batch.changes.map(\.sessionID) == ["router", "worker"])
        #expect(batch.changes.map(\.eventID) == [source, source + 1])
        #expect(batch.changes.map(\.value) == ["continue", "continue"])
        #expect(batch.changes.map(\.destinationSessionID) == ["worker", nil])
        #expect(batch.changes.map(\.sourceEventID) == [nil, source])
        #expect(batch.changes.allSatisfy { $0.clientMessageID == nil })
    }

    @Test func syncProjectsGeneratedMetadataAssistantPhasesAndFailedTurn() throws {
        var client = Client()
        let fetch = try get(client.handle(.sync))
        let metadata = event(1, "InitialMetadata", #"{"session_id":"worker","title":"Trip","summary":"Plan a hike"}"#)
        let commentary = event(2, "AssistantMessage", #"{"session_id":"worker","turn_id":1,"parent_id":1,"content":"Checking…","phase":"Commentary"}"#)
        let final = event(3, "AssistantMessage", #"{"session_id":"worker","turn_id":1,"parent_id":2,"content":"Done","phase":"FinalAnswer"}"#)
        let unspecified = event(4, "AssistantMessage", #"{"session_id":"worker","turn_id":1,"parent_id":3,"content":"Next","phase":"Unspecified"}"#)
        let failed = event(5, "TurnFailed", #"{"session_id":"worker","turn_id":1,"parent_id":4,"input_id":1,"detail":"Provider offline"}"#)
        let batch = try apply(client.handle(reply(fetch.id, page([metadata, commentary, final, unspecified, failed]))), id: fetch.id)
        #expect(batch.changes.map(\.kind) == [.title, .assistant, .assistant, .assistant, .turnFailed])
        #expect(batch.changes.map(\.eventID) == [1, 2, 3, 4, 5])
        #expect(batch.changes.allSatisfy { $0.sessionID == "worker" })
        #expect(batch.changes.map(\.value) == ["Trip", "Checking…", "Done", "Next", "Provider offline"])
        #expect(batch.changes.map(\.summary) == ["Plan a hike", nil, nil, nil, nil])
        #expect(batch.changes.map(\.phase) == [nil, .commentary, .finalAnswer, .unspecified, nil])
        #expect(client.handle(.applyResult(id: fetch.id, success: true)) == .synced(cursor: 5))
    }

    @Test func transportFailureStillAllowsReconciliationAndAnExactExplicitRetry() throws {
        var client = Client()
        let action = Client.Action.send("uncertain \"delivery\"\n💬", clientMessageID: messageID)
        let first = try post(client.handle(action))
        let fetch = try get(client.handle(.sync))
        #expect(client.handle(.httpResult(id: first.id, .failure)) == .failed(.transportFailure))

        let routed = event(2, "UserReceived", #"{"session_id":"router","content":"uncertain \"delivery\"\n💬","client_message_id":"\#(wireMessageID)"}"#)
        let batch = try apply(client.handle(reply(fetch.id, page([routed]))), id: fetch.id)
        #expect(batch.changes.map(\.clientMessageID) == [messageID])
        #expect(batch.changes.map(\.value) == ["uncertain \"delivery\"\n💬"])

        let retry = try post(client.handle(action))
        #expect(retry.id != first.id)
        #expect(retry.path == first.path)
        #expect(retry.bytes == first.bytes)
        #expect(client.handle(.httpResult(id: first.id, .response(status: 204))) == nil)
        #expect(client.handle(.httpResult(id: retry.id, .response(status: 204))) == .sent)
        #expect(client.handle(.applyResult(id: fetch.id, success: true)) == .synced(cursor: 2))
    }

    @Test func conflictIsReportedWithoutRetryingOrAffectingSync() throws {
        var client = Client()
        let fetch = try get(client.handle(.sync))
        let send = try post(client.handle(.send("conflict", clientMessageID: messageID)))
        #expect(client.handle(.httpResult(id: send.id, .response(status: 409))) == .failed(.httpStatus(409)))
        #expect(client.handle(reply(fetch.id, page([]))) == .synced(cursor: 0))
        _ = try post(client.handle(.send("another message")))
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
private let wireMessageID = "01234567-89ab-4cde-8f01-23456789abcd"
private let messageID = UUID(uuidString: wireMessageID)!

private func get(_ effect: Client.Effect?) throws -> (id: Client.RequestID, path: String) {
    guard case .get(let id, let path) = effect else { throw UnexpectedEffect(effect: effect) }
    return (id, path)
}

private func apply(_ effect: Client.Effect?, id: Client.RequestID) throws -> Client.Page {
    guard case .apply(id, let page) = effect else { throw UnexpectedEffect(effect: effect) }
    return page
}

private func post(_ effect: Client.Effect?) throws -> (id: Client.RequestID, path: String, body: [String: String], bytes: Data) {
    guard case .post(let id, let path, let bytes) = effect else { throw UnexpectedEffect(effect: effect) }
    return (id, path, try JSONDecoder().decode([String: String].self, from: bytes), bytes)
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
