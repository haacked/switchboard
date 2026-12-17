import SwiftUI
import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct ReplyDiagramsButtonTests {
  /// The text beside the button keeps the hosted view from being empty when the button hides.
  private func buttonLabels(_ reply: String) -> [String] {
    let hosted = HostedView(
      HStack {
        Text("Reply")
        ReplyDiagramsButton(texts: [reply], help: "")
      })
    return hosted.elements.filter { $0.role == "AXButton" }.map(\.label)
  }

  @Test func aReplyWithoutADiagramShowsNoButton() {
    #expect(buttonLabels("Just prose.\n\n```swift\nlet x = 1\n```").isEmpty)
  }

  @Test func aReplyWithOneDiagramShowsADiagramButton() {
    #expect(buttonLabels("```mermaid\ngraph TD\n  A --> B\n```") == ["Diagram"])
  }

  @Test func aReplyWithTwoDiagramsCountsThem() {
    let reply = "```mermaid\ngraph TD\n  A --> B\n```\n\n```mermaid\ngraph LR\n  C --> D\n```"

    #expect(buttonLabels(reply) == ["Diagrams (2)"])
  }
}
