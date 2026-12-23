import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let token = "tok_FAKE_51c9"

/// The `MCPError` that `body` throws.
private func failure<T>(_ body: () throws -> T) throws -> MCPError {
  do {
    _ = try body()
  } catch {
    return try #require(error as? MCPError, "\(error)")
  }
  throw TestError(description: "expected an MCPError")
}

private func over(limitBy bytes: Int) -> JSON {
  ["structuredContent": .string(String(repeating: "x", count: MCPConnection.maxAnswerBytes + bytes))]
}

/// `MCPConnection` over the real network stack, against `FakeMCP`.
@Suite(.blocking(timeLimit: .seconds(60))) struct MCPHTTPConnectionTests {
  let fake: FakeMCP

  init() throws { fake = try FakeMCP() }

  private func connect(deadline: TimeInterval = 30) throws -> MCPConnection {
    try MCPConnection(
      over: MCPHTTPTransport(
        url: fake.url, headers: ["Authorization": "Bearer \(token)"], secret: token, deadline: deadline))
  }

  private func call(_ tool: String, deadline: TimeInterval = 30) throws -> JSON {
    try connect(deadline: deadline).answer(tool, ["q": 1])
  }

  @Test func theHandshakeOpensOneSessionThatEveryLaterRequestCarries() throws {
    let connection = try connect()
    _ = try connection.callTool("structured", ["q": 1])
    _ = try connection.callTool("text", [:])

    #expect(fake.methods == ["initialize", "notifications/initialized", "tools/call", "tools/call"])
    #expect(
      fake.requests.map { $0.headers["mcp-session-id"] }
        == [nil, "fake-session-1", "fake-session-1", "fake-session-1"])
    #expect(fake.requests.allSatisfy { $0.headers["authorization"] == "Bearer \(token)" })
    #expect(fake.requests.allSatisfy { $0.headers["accept"] == "application/json, text/event-stream" })
    #expect(fake.calls == [["name": "structured", "arguments": ["q": 1]], ["name": "text", "arguments": [:]]])
  }

  @Test func theToolListHoldsEveryPage() throws {
    let names = try connect().listTools().map { $0["name"]?.string }

    #expect(names == ["structured", "text", "prose", "broken"])
  }

  @Test func anAnswerIsStructuredContentOrElseTheTextAsJSON() throws {
    #expect(try call("structured") == ["items": [["id": "A-1"]]])
    #expect(try call("text") == ["items": [["id": "A-2"]]])
  }

  @Test func anSSEAnswerWorks() throws {
    fake.answer("tools/call", .sse)

    #expect(try call("structured") == ["items": [["id": "A-1"]]])
  }

  @Test func proseAnIsErrorResultAndAnUnknownToolAreErrors() throws {
    #expect(try failure { try call("prose") } == .notJSON(tool: "prose", text: "There are no items today."))
    #expect(try failure { try call("broken") } == .tool(name: "broken", text: "no such item"))
    #expect(try failure { try call("absent") }.description == "unknown tool absent")
  }

  @Test func anHTTPErrorCarriesItsStatusAndNotTheToken() throws {
    fake.answer("tools/call", .http(status: 500, body: "saw Bearer \(token)"))

    #expect(try failure { try call("text") } == .http(status: 500, body: "saw Bearer [key]"))
  }

  /// `\u0074` is an escaped `t`, so only the decoded text holds the token.
  @Test(arguments: [
    #"{"id":2,"result":{"isError":true,"content":[{"type":"text","text":"\u0074ok_FAKE_51c9"}]}}"#,
    #"{"id":2,"error":{"message":"\u0074ok_FAKE_51c9"}}"#,
  ])
  func anErrorThatSpellsTheTokenWithAnEscapeDoesNotCarryIt(_ body: String) throws {
    fake.answer("tools/call", .http(status: 200, headers: ["Content-Type": "application/json"], body: body))

    #expect(try failure { try call("text") }.description == "[key]")
  }

  @Test func aTokenThatAnEscapeSpellsInAnObjectKeyIsRedacted() throws {
    let body = #"{"id":2,"result":{"structuredContent":{"\u0074ok_FAKE_51c9":"x"}}}"#
    fake.answer("tools/call", .http(status: 200, headers: ["Content-Type": "application/json"], body: body))

    #expect(try call("structured") == ["[key]": "x"])
  }

  /// The JSON inside the text block spells the token with an escape of its own, which only the second parse decodes.
  @Test func aTokenThatAnEscapeSpellsInsideATextAnswerIsRedacted() throws {
    fake.add(
      "nested",
      result: ["content": [["type": "text", "text": .string(#"{"k":"\u0074ok_FAKE_51c9","\u0074ok_FAKE_51c9":1}"#)]]])

    #expect(try call("nested") == ["k": "[key]", "[key]": 1])

    let connection = try connect()
    let result = try connection.callTool("nested", [:])
    #expect(try connection.textAnswer(of: result, tool: "nested") == ["k": "[key]", "[key]": 1])
  }

  // MARK: The protocol version

  @Test func onlyATransportThatAsksForItSendsTheServersProtocolVersion() throws {
    let connection = try MCPConnection(over: MCPHTTPTransport(url: fake.url, sendsVersion: true))
    _ = try connection.callTool("structured", [:])
    #expect(fake.requests.map { $0.headers["mcp-protocol-version"] } == [nil, "2025-06-18", "2025-06-18"])

    _ = try call("structured")
    #expect(fake.requests.suffix(3).allSatisfy { $0.headers["mcp-protocol-version"] == nil })
  }

  @Test func aVersionThatIsNoDateIsNotSent() throws {
    let body = #"{"id":1,"result":{"protocolVersion":"2025-06-18, x"}}"#
    fake.answer("initialize", .http(status: 200, headers: ["Content-Type": "application/json"], body: body))

    _ = try MCPConnection(over: MCPHTTPTransport(url: fake.url, sendsVersion: true)).callTool("structured", [:])

    #expect(fake.requests.allSatisfy { $0.headers["mcp-protocol-version"] == nil })
  }

  // MARK: The size limit

  @Test func anAnswerOverTheLimitFails() throws {
    fake.add("big", result: over(limitBy: 1))

    #expect(try failure { try call("big") } == .tooLarge(limit: MCPConnection.maxAnswerBytes))
    fake.answer("tools/call", .withoutLength)
    #expect(try failure { try call("big") } == .tooLarge(limit: MCPConnection.maxAnswerBytes))
  }

  @Test func anAnswerJustUnderTheLimitWorks() throws {
    fake.add("large", result: over(limitBy: -1000))

    #expect(try call("large").string?.count == MCPConnection.maxAnswerBytes - 1000)
  }

  // MARK: The deadline

  @Test(arguments: ["initialize", "notifications/initialized", "tools/list"], [FakeMCP.Answer.stall, .drip])
  func aServerThatStallsOrDripsEndsAtTheDeadline(_ method: String, _ answer: FakeMCP.Answer) throws {
    fake.answer(method, answer)
    let start = Date()

    _ = try failure { try connect(deadline: 1).listTools() }

    let took = Date().timeIntervalSince(start)
    #expect(took >= 0.9 && took < 10, "it took \(took) s")
    #expect(fake.methods.last == method)
  }

  // MARK: No retry

  @Test(arguments: [FakeMCP.Answer.drop, .http(status: 500), .http(status: 404), .http(status: 200, body: "x")])
  func aCallThatFailsIsSentOnce(_ answer: FakeMCP.Answer) throws {
    fake.answer("tools/call", answer)

    _ = try failure { try call("structured") }

    #expect(fake.methods == ["initialize", "notifications/initialized", "tools/call"])
  }

  // MARK: Redirects

  @Test(arguments: [301, 302, 303, 307, 308], ["initialize", "tools/call"])
  func aRedirectToAnotherOriginFailsAndSendsNothingThere(_ status: Int, _ method: String) throws {
    let other = try FakeMCP()
    fake.answer(method, .http(status: status, headers: ["Location": other.url.absoluteString]))

    #expect(try failure { try call("structured") } == .redirected(to: other.origin))

    #expect(other.requests.isEmpty)
    #expect(fake.methods.last == method)
  }

  /// The second hop is the one that leaves the origin.
  @Test func aRedirectThatLeavesTheOriginOnALaterHopFails() throws {
    let other = try FakeMCP()
    // A 302 turns the POST into a GET, which has no JSON-RPC method.
    fake.answer("tools/call", .http(status: 302, headers: ["Location": "/next"]))
    fake.answer("", .http(status: 302, headers: ["Location": other.url.absoluteString]))

    #expect(try failure { try call("structured") } == .redirected(to: other.origin))

    #expect(other.requests.isEmpty)
    #expect(fake.requests.last?.path == "/next")
  }
}

/// `BoundedRequest`'s redirect modes over the real network stack, against `FakeMCP`.
@Suite(.blocking(timeLimit: .seconds(60))) struct BoundedRequestTests {
  let fake: FakeMCP

  init() throws { fake = try FakeMCP() }

  private func send(_ redirects: BoundedRequest.Redirects) throws -> (Int, [String: String], Data) {
    var request = URLRequest(url: fake.url, timeoutInterval: 10)
    request.httpMethod = "POST"
    request.httpBody = Data(SwitchboardCore.MCPClient.request(id: 1, method: "tools/call", params: [:]).text.utf8)
    return try BoundedRequest.send(request, maxBytes: 1000, redirects: redirects)
  }

  @Test(arguments: [302, 303, 307, 308], [true, false])
  func aRefusedRedirectSendsNoSecondRequest(_ status: Int, _ sameOrigin: Bool) throws {
    let other = try FakeMCP()
    let target = "\(sameOrigin ? fake.origin : other.origin)/next"
    fake.answer("tools/call", .http(status: status, headers: ["Location": target]))

    #expect { try send(.refused) } throws: { "\($0)".contains("redirected") }

    #expect(fake.requests.map(\.path) == ["/mcp"])
    #expect(other.requests.isEmpty)
  }

  @Test func aRefusingRequestStillGivesAnOrdinaryAnswer() throws {
    fake.answer("tools/call", .http(status: 200, body: "ok"))

    let (status, _, body) = try send(.refused)

    #expect(status == 200)
    #expect(String(decoding: body, as: UTF8.self) == "ok")
  }

  /// A 302 turns the POST into a GET, which the fake answers with 202.
  @Test func theSameOriginModeFollowsARedirectOnTheOrigin() throws {
    fake.answer("tools/call", .http(status: 302, headers: ["Location": "/next"]))

    #expect(try send(.sameOrigin).0 == 202)

    #expect(fake.requests.map(\.path) == ["/mcp", "/next"])
  }
}

/// `MCPConnection` over stdio, against Fixtures/mcp-stdio-stub.
@Suite(.blocking(timeLimit: .seconds(60))) struct MCPStdioConnectionTests {
  static let stub = Instance.root.appendingPathComponent("Tests/IntegrationTests/Fixtures/mcp-stdio-stub").path

  private func run<T>(_ mode: String = "", timeout: Double = 30, _ body: (MCPConnection) throws -> T) throws -> T {
    let server = try MCPStdioTransport(
      program: Self.stub, arguments: [FakeMCP.fixture, mode], environment: ["PATH": "/usr/bin:/bin", "ONLY": "1"],
      timeout: timeout)
    defer { server.close() }
    return try body(try MCPConnection(over: server))
  }

  private func call(_ tool: String, _ mode: String = "", timeout: Double = 30) throws -> JSON {
    try run(mode, timeout: timeout) { try $0.answer(tool, [:]) }
  }

  @Test func itListsEveryPageAndCallsTools() throws {
    try run { (connection: MCPConnection) throws -> Void in
      #expect(try connection.listTools().map { $0["name"]?.string } == ["structured", "text", "prose", "broken"])
      #expect(try connection.callTool("structured", [:])["structuredContent"] == ["items": [["id": "A-1"]]])
      #expect(try failure { try connection.callTool("broken", [:]) } == .tool(name: "broken", text: "no such item"))
      #expect(
        try failure { try connection.callTool("absent", [:]) }
          == .rpc(method: "tools/call", error: ["code": -32602, "message": "unknown tool absent"]))
    }
  }

  @Test func theServerGetsOnlyTheGivenEnvironment() throws {
    let names = try call("env")["names"]?.array?.compactMap(\.string) ?? []

    #expect(names.contains("ONLY"))
    #expect(!names.contains("HOME"))
  }

  @Test func linesThatAreNotTheAnswerAreSkipped() throws {
    #expect(try call("structured", "noisy") == ["items": [["id": "A-1"]]])
  }

  /// The server blocks on the rest of its answer, so only a signal ends it before the 30 s deadline.
  @Test func anAnswerOverTheLimitFailsBeforeTheDeadline() throws {
    let start = Date()

    #expect(try failure { try call("structured", "big") } == .tooLarge(limit: MCPConnection.maxAnswerBytes))

    #expect(Date().timeIntervalSince(start) < 20)
  }

  /// python3 can take over a second to start under load, so the deadline leaves room for the handshake.
  @Test func aServerThatIgnoresSIGTERMEndsAfterTheDeadline() throws {
    let start = Date()

    #expect(try failure { try call("structured", "silent", timeout: 5) } == .timedOut(5))

    #expect(Date().timeIntervalSince(start) < 30)
  }

  /// The call fills the pipe that the server doesn't read.
  @Test func aWriteThatTheServerDoesNotReadEndsAtTheDeadline() throws {
    let big: JSON = ["text": .string(String(repeating: "x", count: 1_000_000))]

    #expect(try failure { try run("deaf", timeout: 5) { try $0.callTool("text", big) } } == .timedOut(5))
  }

  /// The child keeps stdout open for 20 s, so the read gets no end of file.
  @Test func aChildThatHoldsTheOutputOpenDoesNotOutlastTheDeadline() throws {
    let start = Date()
    let server = try MCPStdioTransport(
      program: Self.stub, arguments: [FakeMCP.fixture, "orphan"], environment: ["PATH": "/usr/bin:/bin"], timeout: 5)
    defer { server.close() }
    let connection = try MCPConnection(over: server)

    #expect(try failure { try connection.callTool("text", [:]) } == .timedOut(5))
    #expect(server.terminate() == "the server left a child")

    #expect(Date().timeIntervalSince(start) < 18)
  }

  @Test func aProgramThatDoesNotExistIsALaunchError() throws {
    let error = try failure {
      try MCPStdioTransport(program: "/no/such/program", arguments: [], environment: [:], timeout: 5)
    }

    #expect(error.description.hasPrefix("can't run /no/such/program"))
  }
}
