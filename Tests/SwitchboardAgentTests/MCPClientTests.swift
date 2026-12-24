import Foundation
import Testing

@testable import SwitchboardCore

private func reply(_ body: String, _ contentType: String?) throws -> JSON {
  try MCPClient.reply(body: body, contentType: contentType, id: 3, method: "tools/call")
}

private func failure<T>(_ body: () throws -> T) -> MCPError? {
  do {
    _ = try body()
    return nil
  } catch {
    return error as? MCPError
  }
}

@Suite struct MCPClientReplyTests {
  static let toolResult = #"{"content":[{"type":"text","text":"{\"results\":[]}"}]}"#

  @Test(arguments: ["application/json", "application/json; charset=utf-8", nil])
  func aJSONBodyGivesItsResult(_ contentType: String?) throws {
    let result = try reply(#"{"jsonrpc":"2.0","id":3,"result":\#(Self.toolResult)}"#, contentType)

    #expect(result == JSON.parse(Self.toolResult))
  }

  @Test func anSSEBodyGivesTheResultOfTheEventWithTheRequestsId() throws {
    let body = """
      : keep-alive

      event: message
      data: {"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}

      event: message
      data: {"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"wrong"}]}}

      event: message
      data: {"jsonrpc":"2.0","id":3,"result":\(Self.toolResult)}


      """

    #expect(try reply(body, "text/event-stream; charset=utf-8") == JSON.parse(Self.toolResult))
  }

  @Test func anSSEBodyWithCRLFLineEndsParses() throws {
    let body =
      ": ping\r\n\r\nevent: message\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n\r\n"
      + "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":3,\"result\":\(Self.toolResult)}\r\n\r\n"

    #expect(try reply(body, "text/event-stream") == JSON.parse(Self.toolResult))
  }

  @Test func anSSEBodyWhoseLastEventHasNoBlankLineParses() throws {
    let body = "data: {\"jsonrpc\":\"2.0\",\"id\":3,\"result\":\(Self.toolResult)}"

    #expect(try reply(body, "text/event-stream") == JSON.parse(Self.toolResult))
  }

  @Test func anSSEBodyWithoutTheRequestsIdIsAnError() {
    let body = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n\n"

    #expect(failure { try reply(body, "text/event-stream") } == .notJSONRPC(body))
  }

  @Test(arguments: ["", "not json", "<html>Bad gateway</html>", "5", #"{"jsonrpc":"2.0","id":2,"result":{}}"#])
  func aBodyWithoutTheAnswerIsAnError(_ body: String) {
    #expect(failure { try reply(body, "application/json") } == .notJSONRPC(body))
  }

  /// A server that couldn't read the request's id answers with a null id.
  @Test(arguments: ["3", "null"])
  func aJSONRPCErrorCarriesTheMethodAndTheError(_ id: String) {
    let body = #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32603,"message":"boom"}}"#

    #expect(
      failure { try reply(body, "application/json") }
        == .rpc(method: "tools/call", error: ["code": -32603, "message": "boom"]))
  }

  @Test func anAnswerWithoutAResultIsAnError() {
    #expect(failure { try reply(#"{"jsonrpc":"2.0","id":3}"#, nil) } == .noResult)
  }
}

@Suite struct MCPClientAnswerTests {
  static func text(_ blocks: String...) -> JSON {
    .array(blocks.map { ["type": "text", "text": .string($0)] })
  }

  @Test func structuredContentWinsOverTheText() throws {
    let result: JSON = ["structuredContent": ["n": 1], "content": Self.text(#"{"n":2}"#)]

    #expect(try MCPClient.answer(of: result, tool: "t") == ["n": 1])
  }

  @Test func aNullStructuredContentIsAbsent() throws {
    let result: JSON = ["structuredContent": .null, "content": Self.text(#"{"n":2}"#)]

    #expect(try MCPClient.answer(of: result, tool: "t") == ["n": 2])
  }

  @Test func theTextBlocksAreParsedTogether() throws {
    #expect(try MCPClient.answer(of: ["content": Self.text("{\"n\":", "2}")], tool: "t") == ["n": 2])
  }

  @Test(arguments: ["No findings today.", ""])
  func proseIsAnErrorThatNamesTheTool(_ prose: String) {
    let error = failure { try MCPClient.answer(of: ["content": Self.text(prose)], tool: "list_things") }

    #expect(error == .notJSON(tool: "list_things", text: prose))
    #expect(error?.description.contains("list_things") == true)
  }

  @Test func isErrorIsAnErrorWithTheTextAsItsMessage() {
    let result: JSON = ["isError": true, "structuredContent": ["n": 1], "content": Self.text("no such item")]

    let error = failure { try MCPClient.checked(result, tool: "t") }

    #expect(error == .tool(name: "t", text: "no such item"))
    #expect(error?.description == "no such item")
  }

  @Test func isErrorWithoutTextNamesTheTool() {
    #expect(failure { try MCPClient.checked(["isError": true], tool: "t") }?.description == "the tool t failed")
  }
}

@Suite struct RedactingTests {
  @Test(
    arguments: [
      ("x tok y", "x [key] y"),
      (["a": "tok"], ["a": "[key]"]),
      (["tok": "x"], ["[key]": "x"]),
      (["a tok": ["tok": "tok"]], ["a [key]": ["[key]": "[key]"]]),
      (["tok", 1, .null, true, ["tok": 1]], ["[key]", 1, .null, true, ["[key]": 1]]),
      (["tok": "x", "[key]": "y"], ["[key]": "y"]),
      (["a": ["b": "c"]], ["a": ["b": "c"]]),
    ] as [(JSON, JSON)])
  func everyStringAndKeyLosesTheSecret(_ value: JSON, _ redacted: JSON) {
    #expect(value.redacting("tok") == redacted)
  }

  @Test func anEmptySecretChangesNothing() {
    let value: JSON = ["tok": ["tok", 1]]

    #expect(value.redacting("") == value)
  }
}
