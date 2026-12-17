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

@MainActor
@Suite struct ReplyDiagramsButtonTests {
  /// The text beside the button keeps the hosted view from being empty when the button hides.
  private func buttonLabels(_ texts: [String]) -> [String] {
    let hosted = HostedView(
      HStack {
        Text("Reply")
        ReplyDiagramsButton(texts: texts, help: ReplyDiagramsButton.help(for: .manager))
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

  @Test func aManagerConversationsHelpNamesTheConversation() {
    #expect(ReplyDiagramsButton.help(for: .manager) == "Show the Mermaid diagrams in this conversation")
  }

  @Test(arguments: [SessionKind.work, .chat, .operator, .operatorChat])
  func everyOtherKindsHelpNamesTheLastReply(kind: SessionKind) {
    #expect(ReplyDiagramsButton.help(for: kind) == "Show the Mermaid diagrams in the last reply")
  }

  // MARK: diagramSources

  /// Message 2 of a reported Manager conversation, whose inline run of three backticks opens no fence.
  @Test func anInlineRunOfBackticksBeforeMermaidListsNoDiagrams() {
    #expect(
      ReplyDiagramsButton.diagramSources(["- **Inbox:** ```mermaid code fences render as diagrams."]).isEmpty)
  }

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

  @Test(arguments: [SessionKind.work, .chat, .operator, .operatorChat])
  func aSessionThatIsNotAManagerConversationListsOnlyTheLastReply(kind: SessionKind) {
    var s = needsItem("w")
    s.kind = kind
    s.lastReply = "plain"
    let model = model([s], logs: ["w": [assistant(fence(diagramA))]])

    #expect(model.diagramTexts(for: s) == ["plain"])
  }

  @Test func aReplyThatIsAlsoTheNewestLogMessageListsItsDiagramOnce() {
    let reply = "The flow:\n\n\(fence(diagramA))"
    let s = conversation(lastReply: reply)
    let model = model([s], logs: ["m": [user("Draw it."), assistant(reply)]])

    #expect(ReplyDiagramsButton.diagramSources(model.diagramTexts(for: s)) == [diagramA])
  }
}
