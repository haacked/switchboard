import Foundation
import Testing

@testable import SwitchboardCore

/// The text that posthog's services/mcp/src/tools/exec.ts sends when the key lacks a scope that a tool needs.
private let missingScopeText =
  #"Tool "inbox-report-actions-run" exists, but this MCP connection is missing the required scope(s): inbox:write, task:write. Create a personal API key with these scopes and connect again. Logging in to PostHog in a browser does not update MCP permissions."#

private func lowercased(_ headers: [String: String]) -> [String: String] {
  Dictionary(headers.map { ($0.key.lowercased(), $0.value) }) { first, _ in first }
}

private func data(_ text: String) -> Data { Data(text.utf8) }

private func selfDrivingError(_ body: () throws -> Void) -> SelfDrivingError? {
  do {
    try body()
    return nil
  } catch let error as SelfDrivingError {
    return error
  } catch {
    Issue.record("expected a SelfDrivingError, got \(error)")
    return nil
  }
}

// MARK: - The read-only rule

/// The header is absent on a request if and only if the operation's tool is exactly a member of WRITE_TOOLS.
@Suite struct PostHogMCPReadOnlyTests {
  @Test func theRunToolIsAWrite() {
    #expect(!PostHogMCP.readOnly(tool: "inbox-report-actions-run"))
  }

  @Test(arguments: [
    "inbox-reports-list", "inbox-reports-retrieve", "inbox-report-actions-run ", " inbox-report-actions-run",
    "INBOX-REPORT-ACTIONS-RUN", "Inbox-Report-Actions-Run", "inbox-report-actions-list", "inbox-report-actions-run-x",
    "inbox-report-actions-ru", "inbox-report-actions-run\n", "", "exec",
  ])
  func everyOtherNameIsReadOnly(_ tool: String) {
    #expect(PostHogMCP.readOnly(tool: tool))
  }

  @Test(arguments: [
    "inbox-reports-list", "inbox-reports-retrieve", "INBOX-REPORT-ACTIONS-RUN", "inbox-report-actions-run ",
    "inbox-report-actions-list", "inbox-report-actions-run-x",
  ])
  func theHeadersOfAReadToolSayReadOnly(_ tool: String) {
    for session in [nil, "s1"] as [String?] {
      let headers = lowercased(PostHogMCP.headers(key: "phx_k", projectId: 2, tool: tool, session: session))

      #expect(headers["x-posthog-read-only"] == "true", "\(tool), session \(session ?? "none")")
    }
  }

  @Test func theHeadersOfTheRunToolLeaveOutTheReadOnlyHeader() {
    for session in [nil, "s1"] as [String?] {
      let headers = lowercased(
        PostHogMCP.headers(key: "phx_k", projectId: 2, tool: "inbox-report-actions-run", session: session))

      #expect(headers["x-posthog-read-only"] == nil, "session \(session ?? "none")")
    }
  }
}

// MARK: - Headers

@Suite struct PostHogMCPHeaderTests {
  @Test func everyRequestCarriesTheKeyTheProjectTheModeAndTheContentTypes() {
    let headers = lowercased(PostHogMCP.headers(key: "phx_k", projectId: 2, tool: "inbox-reports-list", session: nil))

    #expect(headers["authorization"] == "Bearer phx_k")
    #expect(headers["x-posthog-project-id"] == "2")
    #expect(headers["x-posthog-mcp-mode"] == "cli")
    #expect(headers["accept"] == "application/json, text/event-stream")
    #expect(headers["content-type"] == "application/json")
  }

  @Test func theFirstRequestHasNoSessionHeader() {
    let headers = lowercased(PostHogMCP.headers(key: "phx_k", projectId: 2, tool: "inbox-reports-list", session: nil))

    #expect(headers["mcp-session-id"] == nil)
  }

  @Test func aLaterRequestCarriesTheSession() {
    let headers = lowercased(
      PostHogMCP.headers(key: "phx_k", projectId: 31, tool: "inbox-report-actions-run", session: "sess-9"))

    #expect(headers["mcp-session-id"] == "sess-9")
    #expect(headers["x-posthog-project-id"] == "31")
  }
}

// MARK: - The exec command

@Suite struct PostHogMCPExecCommandTests {
  static let listArgs: JSON = [
    "suggested_reviewers": "01991b99-37a2-0000-f5df-b09b03210908,0179f65d-1090-0000-2a9c-4e8901b967bb",
    "view": "actionable", "unclaimed": true, "sort": "priority", "include_source_metadata": false, "limit": 200,
  ]

  @Test func theCommandCallsTheToolAsJSON() throws {
    let command = PostHogMCP.execCommand(tool: "inbox-reports-list", args: Self.listArgs)

    #expect(command.hasPrefix("call --json inbox-reports-list {"))
  }

  @Test func theArgumentsAfterTheToolParseBackToTheArguments() throws {
    let command = PostHogMCP.execCommand(tool: "inbox-reports-list", args: Self.listArgs)
    let prefix = "call --json inbox-reports-list "
    try #require(command.hasPrefix(prefix))

    #expect(JSON.parse(String(command.dropFirst(prefix.count))) == Self.listArgs)
  }

  /// The exec tool refuses a command of several lines, so the arguments are compact JSON with no raw newline.
  @Test func anArgumentWithANewlineLeavesTheCommandOnOneLine() throws {
    let args: JSON = ["id": "abc", "message": "line one\nline two\r\nline three"]

    let command = PostHogMCP.execCommand(tool: "inbox-report-actions-run", args: args)

    #expect(!command.contains("\n"))
    #expect(!command.contains("\r"))
    #expect(JSON.parse(String(command.dropFirst("call --json inbox-report-actions-run ".count))) == args)
  }
}

// MARK: - Replies

@Suite struct PostHogMCPReplyTests {
  static let toolResult = #"{"content":[{"type":"text","text":"{\"results\":[]}"}]}"#

  @Test(arguments: ["application/json", "application/json; charset=utf-8"])
  func aJSONBodyGivesItsResult(_ contentType: String) throws {
    let body = #"{"jsonrpc":"2.0","id":3,"result":\#(Self.toolResult)}"#

    let result = try PostHogMCP.reply(body: data(body), contentType: contentType, id: 3)

    #expect(result == JSON.parse(Self.toolResult))
  }

  @Test func anSSEBodyGivesTheResultOfTheEventWithTheRequestsId() throws {
    let body = """
      : keep-alive

      event: message
      data: {"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}

      event: message
      data: {"jsonrpc":"2.0","id":3,"result":\(Self.toolResult)}


      """

    let result = try PostHogMCP.reply(body: data(body), contentType: "text/event-stream", id: 3)

    #expect(result == JSON.parse(Self.toolResult))
  }

  @Test func anSSEEventWithAnotherIdIsSkipped() throws {
    let body = """
      event: message
      data: {"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"wrong"}]}}

      event: message
      data: {"jsonrpc":"2.0","id":3,"result":\(Self.toolResult)}


      """

    let result = try PostHogMCP.reply(body: data(body), contentType: "text/event-stream; charset=utf-8", id: 3)

    #expect(result == JSON.parse(Self.toolResult))
  }

  @Test func anSSEBodyWithCRLFLineEndsParses() throws {
    let body =
      ": ping\r\n\r\nevent: message\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n\r\n"
      + "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":3,\"result\":\(Self.toolResult)}\r\n\r\n"

    let result = try PostHogMCP.reply(body: data(body), contentType: "text/event-stream", id: 3)

    #expect(result == JSON.parse(Self.toolResult))
  }

  @Test func anSSEBodyWithoutTheRequestsIdIsAnError() {
    let body = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n\n"

    #expect(throws: (any Error).self) {
      try PostHogMCP.reply(body: data(body), contentType: "text/event-stream", id: 3)
    }
  }

  @Test func aJSONRPCErrorIsAnErrorWithTheServersText() throws {
    let body = #"{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"Internal error: upstream timed out"}}"#

    let error = try #require(
      selfDrivingError { _ = try PostHogMCP.reply(body: data(body), contentType: "application/json", id: 3) })

    #expect(error.code == .other)
    #expect(error.message.contains("upstream timed out"))
  }

  @Test func aJSONRPCErrorWithTheScopeTextIsAScopeError() throws {
    let body: JSON = ["jsonrpc": "2.0", "id": 3, "error": ["code": -32600, "message": .string(missingScopeText)]]

    let error = try #require(
      selfDrivingError { _ = try PostHogMCP.reply(body: data(body.text), contentType: "application/json", id: 3) })

    #expect(error.code == .scope)
    #expect(error.scopes == ["inbox:write", "task:write"])
  }

  @Test func anIsErrorToolResultIsAnErrorWithTheToolsText() throws {
    let body =
      #"{"jsonrpc":"2.0","id":3,"result":{"isError":true,"content":[{"type":"text","text":"409 report_action_run_active: a run already works on the pull request"}]}}"#

    let error = try #require(
      selfDrivingError { _ = try PostHogMCP.reply(body: data(body), contentType: "application/json", id: 3) })

    #expect(error.code == .other)
    #expect(error.message.contains("report_action_run_active"))
  }

  @Test func anIsErrorToolResultWithTheScopeTextIsAScopeError() throws {
    let result: JSON = ["isError": true, "content": [["type": "text", "text": .string(missingScopeText)]]]
    let body: JSON = ["jsonrpc": "2.0", "id": 3, "result": result]

    let error = try #require(
      selfDrivingError { _ = try PostHogMCP.reply(body: data(body.text), contentType: "application/json", id: 3) })

    #expect(error.code == .scope)
    #expect(error.scopes == ["inbox:write", "task:write"])
  }

  @Test(arguments: ["", "not json", "<html>Bad gateway</html>"])
  func aBodyThatIsNotJSONIsAnError(_ body: String) {
    #expect(throws: (any Error).self) {
      try PostHogMCP.reply(body: data(body), contentType: "application/json", id: 3)
    }
  }
}

// MARK: - Error classification

@Suite struct PostHogMCPClassifyTests {
  @Test func a401IsRefused() {
    let error = PostHogMCP.classify(status: 401, text: #"{"detail":"Invalid personal API key."}"#)

    #expect(error.code == .refused)
  }

  @Test func a403WithoutTheScopeTextIsRefused() {
    let error = PostHogMCP.classify(status: 403, text: #"{"detail":"You do not have access to this project."}"#)

    #expect(error.code == .refused)
  }

  @Test func a403WithTheScopeTextIsAScopeErrorWithTheNames() {
    let error = PostHogMCP.classify(status: 403, text: "missing the required scope(s): inbox:write, task:write.")

    #expect(error.code == .scope)
    #expect(error.scopes == ["inbox:write", "task:write"])
  }

  @Test func a200WithTheScopeTextIsAScopeError() {
    let error = PostHogMCP.classify(status: 200, text: missingScopeText)

    #expect(error.code == .scope)
    #expect(error.scopes == ["inbox:write", "task:write"])
  }

  @Test func aPlain500IsOtherWithTheServersText() {
    let error = PostHogMCP.classify(status: 500, text: "Internal Server Error")

    #expect(error.code == .other)
    #expect(error.message.contains("Internal Server Error"))
  }

  @Test func a409IsOtherWithTheServersText() {
    let error = PostHogMCP.classify(
      status: 409, text: #"{"code":"report_action_run_active","detail":"A run works on it."}"#)

    #expect(error.code == .other)
    #expect(error.message.contains("report_action_run_active"))
  }

  @Test(arguments: [401, 403, 500])
  func onlyTheScopeErrorNamesScopes(_ status: Int) {
    #expect(PostHogMCP.classify(status: status, text: "nope").scopes.isEmpty)
  }
}

// MARK: - Scope names

@Suite struct PostHogMCPScopesTests {
  @Test func theNamesRunFromTheColonToTheNextPeriod() {
    #expect(PostHogMCP.scopes(in: missingScopeText) == ["inbox:write", "task:write"])
  }

  @Test func oneScopeIsOneName() {
    #expect(PostHogMCP.scopes(in: "missing the required scope(s): inbox:read. Try again.") == ["inbox:read"])
  }

  @Test func aTextWithoutTheScopePhraseHasNoNames() {
    #expect(PostHogMCP.scopes(in: "Internal Server Error").isEmpty)
  }
}

// MARK: - Redaction

@Suite struct PostHogMCPRedactTests {
  static let key = "phx_FAKEKEY_9f3c2e"

  @Test func theKeyInsideAMessageIsReplaced() {
    #expect(PostHogMCP.redact("bad header Bearer \(Self.key) sent", key: Self.key) == "bad header Bearer [key] sent")
  }

  @Test func everyCopyOfTheKeyIsReplaced() {
    #expect(PostHogMCP.redact("\(Self.key) and \(Self.key)", key: Self.key) == "[key] and [key]")
  }

  @Test func theKeyAtEitherEndIsReplaced() {
    #expect(PostHogMCP.redact("\(Self.key) middle \(Self.key)", key: Self.key) == "[key] middle [key]")
  }

  @Test func theKeyRunTogetherWithItselfIsReplaced() {
    #expect(!PostHogMCP.redact("\(Self.key)\(Self.key)", key: Self.key).contains(Self.key))
  }

  @Test func aMessageWithoutTheKeyIsUnchanged() {
    #expect(PostHogMCP.redact("nothing secret here", key: Self.key) == "nothing secret here")
  }

  @Test func anEmptyKeyChangesNothing() {
    #expect(PostHogMCP.redact("nothing secret here", key: "") == "nothing secret here")
  }
}

// MARK: - The claim tool

/// The read-only header is absent only for the run tool and exactly `inbox-reports-claim`.
@Suite struct PostHogMCPClaimToolTests {
  @Test func theClaimToolIsInboxReportsClaim() {
    #expect(PostHogMCP.claimTool == "inbox-reports-claim")
  }

  @Test func theWriteToolsAreExactlyTheRunAndTheClaimTools() {
    #expect(PostHogMCP.writeTools == ["inbox-report-actions-run", "inbox-reports-claim"])
  }

  @Test func theClaimToolIsAWrite() {
    #expect(!PostHogMCP.readOnly(tool: "inbox-reports-claim"))
  }

  @Test(arguments: [
    "inbox-reports-claim ", " inbox-reports-claim", "INBOX-REPORTS-CLAIM", "Inbox-Reports-Claim",
    "inbox-reports-claim-x",
    "inbox-reports-clai", "inbox-reports-claim\n", "inbox-report-claim", "inbox-reports-claims",
    "inbox-reports-release",
    "inbox-reports-list", "inbox-reports-retrieve", "", "exec",
  ])
  func aNameThatIsNotExactlyAWriteToolIsReadOnly(_ tool: String) {
    #expect(PostHogMCP.readOnly(tool: tool))
  }

  @Test func theHeadersOfTheClaimToolLeaveOutTheReadOnlyHeader() {
    for session in [nil, "s1"] as [String?] {
      let headers = lowercased(
        PostHogMCP.headers(key: "phx_k", projectId: 2, tool: "inbox-reports-claim", session: session))

      #expect(headers["x-posthog-read-only"] == nil, "session \(session ?? "none")")
    }
  }

  /// sbd never sends a task id, which PostHog would read as a task's claim.
  @Test(arguments: ["inbox-reports-claim", "inbox-report-actions-run", "inbox-reports-retrieve"])
  func noRequestCarriesATaskId(_ tool: String) {
    for session in [nil, "s1"] as [String?] {
      let headers = lowercased(PostHogMCP.headers(key: "phx_k", projectId: 2, tool: tool, session: session))

      #expect(headers["x-posthog-task-id"] == nil, "\(tool), session \(session ?? "none")")
    }
  }
}
