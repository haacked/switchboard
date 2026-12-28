import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

private let diagramA = "graph TD\n  A --> B"
private let diagramB = "graph LR\n  C --> D"
private let diagramC = "sequenceDiagram\n  Alice->>Bob: hi"

private func fence(_ source: String) -> String { "```mermaid\n\(source)\n```" }

/// One text each, whose diagrams are distinct.
private let singleReplies: [String] = [
  "",
  "Just prose.\n\n```swift\nlet x = 1\n```",
  "Two flows:\n\n\(fence(diagramA))\n\nand\n\n\(fence(diagramB))",
  "- item\n\n  ```mermaid\n  flowchart LR\n    A --> B\n  ```\n\n> ```mermaid\n> graph TD\n>   C --> D\n> ```",
]

/// A reply as the Stop hook reports it. Its first line is an indented code block, so the fence after it is a diagram.
private let indentedReply = "    ```text\n\n\(fence(diagramA))"
/// The same reply as the chat log holds it. Its first line opens a code block that holds the fence, so it has no
/// diagram.
private let unindentedReply = "```text\n\n\(fence(diagramA))"

/// A last reply and the texts of the chat log's assistant messages, oldest first, with the diagrams that the button
/// lists for them.
struct ReplyPlace: CustomTestStringConvertible, Sendable {
  let testDescription: String
  var reply: String?
  var log: [String]?
  let diagrams: [String]
}

private let replyPlaces: [ReplyPlace] = [
  ReplyPlace(testDescription: "the log has not loaded", reply: fence(diagramA), log: nil, diagrams: [diagramA]),
  ReplyPlace(testDescription: "the log is empty", reply: fence(diagramA), log: [], diagrams: [diagramA]),
  ReplyPlace(
    testDescription: "the log lacks the reply", reply: fence(diagramB), log: [fence(diagramA)],
    diagrams: [diagramB, diagramA]),
  ReplyPlace(
    testDescription: "the log lacks a reply that has no diagram", reply: "Done.",
    log: [fence(diagramA), fence(diagramB)], diagrams: [diagramB, diagramA]),
  ReplyPlace(
    testDescription: "the reply is the newest message", reply: fence(diagramB),
    log: [fence(diagramA), fence(diagramB)], diagrams: [diagramB, diagramA]),
  ReplyPlace(
    testDescription: "the log holds one message after the reply", reply: fence(diagramA),
    log: [fence(diagramA), fence(diagramB)], diagrams: [diagramB, diagramA]),
  ReplyPlace(
    testDescription: "the log holds two messages after the reply", reply: fence(diagramA),
    log: [fence(diagramA), fence(diagramB), fence(diagramC)], diagrams: [diagramC, diagramB, diagramA]),
  ReplyPlace(
    testDescription: "the log holds a message after a reply that the hook reported with outer whitespace",
    reply: "\n\(fence(diagramA))\n\n", log: [fence(diagramA), fence(diagramB)], diagrams: [diagramB, diagramA]),
  ReplyPlace(
    testDescription: "the newest message is a reply that the hook reported with outer whitespace",
    reply: "\(fence(diagramB))\n", log: [fence(diagramA), fence(diagramB)], diagrams: [diagramB, diagramA]),
  ReplyPlace(
    testDescription: "the reply is the newest message and an older one", reply: fence(diagramA),
    log: [fence(diagramA), fence(diagramB), fence(diagramA)], diagrams: [diagramA, diagramB]),
  ReplyPlace(
    testDescription: "the newest message is a reply whose indentation the log lacks", reply: indentedReply,
    log: [fence(diagramB), unindentedReply], diagrams: [diagramA, diagramB]),
  ReplyPlace(
    testDescription: "the log holds a message after a reply whose indentation the log lacks", reply: indentedReply,
    log: [unindentedReply, fence(diagramB)], diagrams: [diagramB, diagramA]),
  ReplyPlace(
    testDescription: "a reply whose indentation the log lacks is the newest message and an older one",
    reply: indentedReply, log: [unindentedReply, fence(diagramB), unindentedReply], diagrams: [diagramA, diagramB]),
  ReplyPlace(
    testDescription: "the session has no reply", reply: nil, log: [fence(diagramA), fence(diagramB)],
    diagrams: [diagramB, diagramA]),
]

/// One change to a Manager conversation, whether the session view reads the chat log again after it, and whether the
/// model drops the stored log when a refresh reports it.
struct LogKeyChange: CustomTestStringConvertible, Sendable {
  let testDescription: String
  let change: @Sendable (inout SessionSummary) -> Void
  let reloads: Bool
  var dropsLog = false
}

private let logKeyChanges: [LogKeyChange] = [
  LogKeyChange(
    testDescription: "/clear starts another conversation", change: { $0.claudeSessionId = "next" }, reloads: true,
    dropsLog: true),
  LogKeyChange(
    testDescription: "the reply grows", change: { $0.lastReply = "A longer reply." }, reloads: true),
  LogKeyChange(testDescription: "the state changes", change: { $0.state = .working }, reloads: true),
  LogKeyChange(testDescription: "the state starts again", change: { $0.since = 5 }, reloads: true),
  LogKeyChange(testDescription: "a tool call runs", change: { $0.lastActivity = 5 }, reloads: false),
  LogKeyChange(testDescription: "nothing changes", change: { _ in }, reloads: false),
]

@MainActor
@Suite struct ReplyDiagramsButtonTests {
  /// The text beside the button keeps the hosted view from being empty when the button hides.
  private func buttonLabels(_ texts: [String]) -> [String] {
    let hosted = HostedView(
      HStack {
        Text("Reply")
        ReplyDiagramsButton(texts: texts, kind: .manager)
      })
    return hosted.elements.filter { $0.role == "AXButton" }.map(\.label)
  }

  private func assistant(_ text: String) -> ChatMessage { ChatMessage(role: .assistant, text: text, t: 0) }

  private func user(_ text: String) -> ChatMessage { ChatMessage(role: .user, text: text, t: 0) }

  /// Manager conversation `id` with `lastReply` as its hook's last reply.
  private func conversation(_ id: String = "m", lastReply: String?) -> SessionSummary {
    var s = needsItem(id, manager: true)
    s.lastReply = lastReply
    return s
  }

  /// A model with `sessions` and each log in `logs` under its session id.
  private func model(_ sessions: [SessionSummary], logs: [String: [ChatMessage]]) -> BoardModel {
    let model = appliedModel(sessions)
    for (id, log) in logs { model.chatLogs[id] = log }
    return model
  }

  // MARK: Button label

  @Test func aReplyWithoutADiagramShowsNoButton() {
    #expect(buttonLabels(["Just prose.\n\n```swift\nlet x = 1\n```"]).isEmpty)
  }

  @Test func aReplyWithOneDiagramShowsADiagramButton() {
    #expect(buttonLabels([fence(diagramA)]) == ["Diagram"])
  }

  @Test func aReplyWithTwoDiagramsCountsThem() {
    #expect(buttonLabels(["\(fence(diagramA))\n\n\(fence(diagramB))"]) == ["Diagrams (2)"])
  }

  /// The Manager draws a diagram, and its next reply has none.
  @Test func aManagerConversationWhoseOnlyDiagramIsInAnOlderReplyShowsADiagramButton() {
    let reply = "Anything else?"
    let s = conversation(lastReply: reply)
    let model = model(
      [s], logs: ["m": [user("Draw the flow."), assistant(fence(diagramA)), user("Thanks."), assistant(reply)]])

    #expect(buttonLabels(model.diagramTexts(for: s)) == ["Diagram"])
  }

  // MARK: Help

  @Test(arguments: [SessionKind.manager, .chat])
  func aConversationsHelpNamesTheConversation(kind: SessionKind) {
    #expect(ReplyDiagramsButton.help(for: kind) == "Show the Mermaid diagrams in this conversation")
  }

  @Test(arguments: SessionKind.allCases.filter { $0 != .manager && $0 != .chat })
  func everyOtherKindsHelpNamesTheLastReply(kind: SessionKind) {
    #expect(ReplyDiagramsButton.help(for: kind) == "Show the Mermaid diagrams in the last reply")
  }

  // MARK: diagramSources

  @Test(arguments: singleReplies)
  func oneTextListsTheSameDiagramsAsTheParser(text: String) {
    #expect(ReplyDiagramsButton.diagramSources([text]) == MarkdownBlock.mermaidSources(text))
  }

  @Test func diagramsOfSeveralTextsKeepTextOrderThenDocumentOrder() {
    let texts = ["\(fence(diagramA))\n\n\(fence(diagramB))", fence(diagramC)]

    #expect(ReplyDiagramsButton.diagramSources(texts) == [diagramA, diagramB, diagramC])
  }

  @Test func aDiagramInTwoTextsShowsOnceAtTheNewerPosition() {
    #expect(
      ReplyDiagramsButton.diagramSources([fence(diagramA), fence(diagramB), fence(diagramA)]) == [diagramA, diagramB])
  }

  @Test func aDiagramRepeatedInOneTextShowsOnce() {
    let text = "\(fence(diagramA))\n\nAgain:\n\n\(fence(diagramA))"

    #expect(ReplyDiagramsButton.diagramSources([text]) == [diagramA])
  }

  @Test(arguments: [[], [""]] as [[String]])
  func noTextOrAnEmptyTextListsNoDiagrams(texts: [String]) {
    #expect(ReplyDiagramsButton.diagramSources(texts).isEmpty)
  }

  // MARK: diagramTexts(for:)

  @Test func aManagerConversationListsTheLastReplyThenItsAssistantMessagesNewestFirst() {
    let reply = "Starting now."
    let older = "The flow:\n\n\(fence(diagramA))"
    let newer = "No diagram this time."
    let s = conversation(lastReply: reply)
    let model = model([s], logs: ["m": [user("Draw it."), assistant(older), user("Now go."), assistant(newer)]])

    #expect(model.diagramTexts(for: s) == [reply, newer, older])
  }

  @Test(arguments: [nil, []] as [[ChatMessage]?])
  func aConversationWithoutLoggedMessagesListsOnlyTheLastReply(log: [ChatMessage]?) {
    let s = conversation(lastReply: fence(diagramA))
    let model = model([s], logs: log.map { ["m": $0] } ?? [:])

    #expect(model.diagramTexts(for: s) == [fence(diagramA)])
  }

  @Test func aConversationWithoutAReplyOrALogListsOneEmptyText() {
    let s = conversation(lastReply: nil)

    #expect(model([s], logs: [:]).diagramTexts(for: s) == [""])
  }

  @Test func aManagerConversationLeavesOutUserMessagesThatHoldAFence() {
    let pasted = "Can you fix this?\n\n\(fence(diagramA))"
    let notice = "Switchboard: a is ready to merge.\n\n\(fence(diagramB))"
    let s = conversation(lastReply: "Done.")
    let model = model([s], logs: ["m": [user(pasted), user(notice)]])

    #expect(model.diagramTexts(for: s) == ["Done."])
  }

  @Test func eachManagerConversationListsOnlyItsOwnLog() {
    let s = conversation(lastReply: "Done.")
    let other = conversation("m2", lastReply: "Other.")
    let mine = "Mine:\n\n\(fence(diagramB))"
    let model = model([s, other], logs: ["m": [assistant(mine)], "m2": [assistant(fence(diagramA))]])

    #expect(model.diagramTexts(for: s) == ["Done.", mine])
  }

  @Test func aProjectChatKeepsTheDiagramOfAnOlderReply() {
    var s = ofKind(.chat)
    s.lastReply = "Anything else?"
    let model = model([s], logs: [s.id: [assistant(fence(diagramA)), user("Thanks."), assistant("Anything else?")]])

    #expect(ReplyDiagramsButton.diagramSources(model.diagramTexts(for: s)) == [diagramA])
  }

  @Test(arguments: SessionKind.allCases.filter { $0 != .manager && $0 != .chat })
  func aSessionThatIsNotAConversationListsOnlyTheLastReply(kind: SessionKind) {
    var s = ofKind(kind)
    s.lastReply = "plain"
    let model = model([s], logs: ["s1": [assistant(fence(diagramA))]])

    #expect(model.diagramTexts(for: s) == ["plain"])
  }

  @Test(arguments: replyPlaces)
  func aManagerConversationListsItsDiagramsNewestFirst(place: ReplyPlace) {
    let s = conversation(lastReply: place.reply)
    let model = model([s], logs: place.log.map { ["m": $0.map(assistant)] } ?? [:])

    #expect(ReplyDiagramsButton.diagramSources(model.diagramTexts(for: s)) == place.diagrams)
  }

  // MARK: Chat log reload

  @Test(arguments: logKeyChanges)
  func theSessionViewReadsTheChatLogAgain(after change: LogKeyChange) {
    let before = conversation(lastReply: "Done.")
    var after = before
    change.change(&after)

    #expect((BoardModel.conversationLogKey(after) != BoardModel.conversationLogKey(before)) == change.reloads)
  }

  @Test(arguments: logKeyChanges)
  func aRefreshDropsTheStoredLogOnlyWhenTheConversationChanges(after change: LogKeyChange) {
    let before = conversation(lastReply: "Done.")
    let log = [assistant(fence(diagramA)), assistant("Done.")]
    let model = model([before], logs: ["m": log])
    var after = before
    change.change(&after)

    model.apply(.success([after]), followups: nil)

    #expect(model.chatLogs["m"] == (change.dropsLog ? nil : log))
  }

  @Test func aRefreshKeepsTheLogOfAConversationWhenAnotherSessionGetsAnotherConversation() {
    let s = conversation(lastReply: "Done.")
    var other = conversation("m2", lastReply: "Other.")
    let log = [assistant(fence(diagramA))]
    let model = model([s, other], logs: ["m": log, "m2": log])
    other.claudeSessionId = "next"

    model.apply(.success([s, other]), followups: nil)

    #expect(model.chatLogs["m"] == log)
    #expect(model.chatLogs["m2"] == nil)
  }

  @Test func aRefreshDropsTheLogOfAConversationThatAnEarlierRefreshLeftOut() {
    var s = conversation(lastReply: "Done.")
    let other = conversation("m2", lastReply: "Other.")
    let model = model([s, other], logs: ["m": [assistant(fence(diagramA))]])
    model.apply(.success([other]), followups: nil)
    s.claudeSessionId = "next"

    model.apply(.success([s, other]), followups: nil)

    #expect(model.chatLogs["m"] == nil)
  }

  /// `/clear` after an older reply drew a diagram, and then sbd does not answer the read of the new transcript.
  @Test func aFailedReadAfterAnotherConversationStartsListsNoDiagramOfTheOldOne() async {
    var s = conversation(lastReply: "Anything else?")
    let model = model([s], logs: ["m": [assistant(fence(diagramA)), assistant("Anything else?")]])
    let read = Counter()
    model.send = { _, _ in
      read.increment()
      throw Boom()
    }
    s.claudeSessionId = "next"

    model.apply(.success([s]), followups: nil)
    model.loadChatLog("m")
    await settle { read.value > 0 }
    try? await Task.sleep(nanoseconds: 100_000_000)

    #expect(ReplyDiagramsButton.diagramSources(model.diagramTexts(for: s)).isEmpty)
  }

  @Test func aReplyThatIsAlsoTheNewestLogMessageListsItsDiagramOnce() {
    let reply = "The flow:\n\n\(fence(diagramA))"
    let s = conversation(lastReply: reply)
    let model = model([s], logs: ["m": [user("Draw it."), assistant(reply)]])

    #expect(ReplyDiagramsButton.diagramSources(model.diagramTexts(for: s)) == [diagramA])
  }
}
