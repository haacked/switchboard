import Testing

@testable import SwitchboardApp

@Suite struct HookClosedCaptionTests {
  @Test func anAnswerToACommandIsTyped() {
    #expect(CardView.hookClosedCaption(bashCard("touch x")).hasSuffix("Your answer is typed into the terminal."))
  }

  @Test func anAnswerToAQuestionIsAMessage() {
    #expect(CardView.hookClosedCaption(fruitCard()).hasSuffix("sends your answers as a message."))
  }

  @Test func aPromptThatSbdCannotReadIsAnsweredInTheTerminal() throws {
    var fetch = try #require(facts(fetchTurn()).cards.first)
    fetch.hookClosed = true
    #expect(CardView.hookClosedCaption(fetch).hasSuffix("so answer it in the terminal."))
  }
}
