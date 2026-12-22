import Foundation
import Testing

@testable import SwitchboardCore

/// The text that posthog's services/mcp/src/tools/exec.ts sends when the key lacks a scope that a tool needs.
private let missingScopeText =
  #"Tool "inbox-report-actions-run" exists, but this MCP connection is missing the required scope(s): inbox:write, task:write. Create a personal API key with these scopes and connect again. Logging in to PostHog in a browser does not update MCP permissions."#

private func lowercased(_ headers: [String: String]) -> [String: String] {
  Dictionary(headers.map { ($0.key.lowercased(), $0.value) }) { first, _ in first }
}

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
    let headers = lowercased(PostHogMCP.headers(key: "phx_k", projectId: 2, tool: tool))

    #expect(headers["x-posthog-read-only"] == "true", "\(tool)")
  }

  @Test func theHeadersOfTheRunToolLeaveOutTheReadOnlyHeader() {
    let headers = lowercased(
      PostHogMCP.headers(key: "phx_k", projectId: 2, tool: "inbox-report-actions-run"))

    #expect(headers["x-posthog-read-only"] == nil)
  }
}

// MARK: - Headers

@Suite struct PostHogMCPHeaderTests {
  @Test func everyRequestCarriesTheKeyTheProjectAndTheMode() {
    let headers = lowercased(PostHogMCP.headers(key: "phx_k", projectId: 31, tool: "inbox-reports-list"))

    #expect(headers["authorization"] == "Bearer phx_k")
    #expect(headers["x-posthog-project-id"] == "31")
    #expect(headers["x-posthog-mcp-mode"] == "cli")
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

/// The errors that a failed answer of PostHog's MCP endpoint becomes.
@Suite struct PostHogMCPReplyTests {
  /// Reads the body as `MCPConnection` does and maps the error as `PostHogClient` does.
  static func reply(_ body: String) throws {
    do {
      let result = try MCPClient.reply(body: body, contentType: "application/json", id: 3, method: "tools/call")
      _ = try MCPClient.checked(result, tool: "exec")
    } catch let error as MCPError {
      throw PostHogMCP.error(error, tool: "inbox-reports-list")
    }
  }

  @Test func aJSONRPCErrorIsAnErrorWithTheServersText() throws {
    let body = #"{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"Internal error: upstream timed out"}}"#

    let error = try #require(selfDrivingError { try Self.reply(body) })

    #expect(error.code == .other)
    #expect(error.message.contains("upstream timed out"))
  }

  @Test func aJSONRPCErrorWithTheScopeTextIsAScopeError() throws {
    let body: JSON = ["jsonrpc": "2.0", "id": 3, "error": ["code": -32600, "message": .string(missingScopeText)]]

    let error = try #require(selfDrivingError { try Self.reply(body.text) })

    #expect(error.code == .scope)
    #expect(error.scopes == ["inbox:write", "task:write"])
  }

  @Test func anIsErrorToolResultIsAnErrorWithTheToolsText() throws {
    let body =
      #"{"jsonrpc":"2.0","id":3,"result":{"isError":true,"content":[{"type":"text","text":"409 report_action_run_active: a run already works on the pull request"}]}}"#

    let error = try #require(selfDrivingError { try Self.reply(body) })

    #expect(error.code == .other)
    #expect(error.message.contains("report_action_run_active"))
  }

  @Test func anIsErrorToolResultWithTheScopeTextIsAScopeError() throws {
    let result: JSON = ["isError": true, "content": [["type": "text", "text": .string(missingScopeText)]]]
    let body: JSON = ["jsonrpc": "2.0", "id": 3, "result": result]

    let error = try #require(selfDrivingError { try Self.reply(body.text) })

    #expect(error.code == .scope)
    #expect(error.scopes == ["inbox:write", "task:write"])
  }

  @Test(arguments: ["", "not json", "<html>Bad gateway</html>", "5"])
  func aBodyThatIsNotJSONRPCSaysSo(_ body: String) throws {
    let error = try #require(selfDrivingError { try Self.reply(body) })

    #expect(error == SelfDrivingError(code: .other, message: "PostHog's answer is not JSON-RPC: \(body)"))
  }

  /// `PostHogClientTests` covers the errors that carry PostHog's own text.
  @Test(arguments: [
    (MCPError.timedOut(30), "PostHog did not answer within 30 s"),
    (.transport("offline"), "the request to PostHog failed: offline"),
    (.noResult, "PostHog's answer has no result"),
    (.notJSON(tool: "exec", text: "a\nb"), "PostHog's inbox-reports-list answered text that isn't JSON: a b"),
    (.redirected(to: "https://b:443"), "PostHog redirected the request to another server, https://b:443"),
    (.tooLarge(limit: 2_000_000), "PostHog's answer is over 2 MB"),
  ])
  func anotherFailureIsOther(_ error: MCPError, _ message: String) {
    #expect(
      PostHogMCP.error(error, tool: "inbox-reports-list") == SelfDrivingError(code: .other, message: message))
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
    let headers = lowercased(
      PostHogMCP.headers(key: "phx_k", projectId: 2, tool: "inbox-reports-claim"))

    #expect(headers["x-posthog-read-only"] == nil)
  }

  /// sbd never sends a task id, which PostHog would read as a task's claim.
  @Test(arguments: ["inbox-reports-claim", "inbox-report-actions-run", "inbox-reports-retrieve"])
  func noRequestCarriesATaskId(_ tool: String) {
    let headers = lowercased(PostHogMCP.headers(key: "phx_k", projectId: 2, tool: tool))

    #expect(headers["x-posthog-task-id"] == nil, "\(tool)")
  }
}
