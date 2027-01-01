import Testing

@testable import SwitchboardApp

@Suite struct HookClosedCaptionTests {
  @Test(arguments: [
    ("bash", "Your answer is typed into the terminal."),
    ("question", "sends your answers as a message."),
    ("webFetch", "so answer it in the terminal."),
  ])
  func aClosedHooksCaptionSaysHowTheCardIsAnswered(_ prompt: String, _ suffix: String) throws {
    var card =
      switch prompt {
      case "bash": bashCard("touch x")
      case "question": fruitCard()
      default: try #require(facts(fetchTurn()).cards.first)
      }
    card.hookClosed = true
    #expect(CardView.hookClosedCaption(card).hasSuffix(suffix))
  }
}
