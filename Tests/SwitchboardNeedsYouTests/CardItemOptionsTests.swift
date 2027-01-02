import Testing

@testable import SwitchboardCore

/// The options and the recommended flags of each kind of approval card's Inbox item.
@Suite struct CardItemOptionsTests {
  private func item(_ kind: Card.Kind) -> TriageItem {
    Triage.cardItem(
      Card(decision: Event(id: 7, session: "s1", t: 1, kind: "x"), kind: kind, tool: "Bash", summary: "a message"))
  }

  @Test(arguments: [
    (Card.Kind.send, ["Send", "Cancel"], [false, false]),
    (.trust, ["Trust", "Exit"], [true, false]),
    (.mcp, ["Allow", "Deny"], [true, false]),
    (.script, ["Allow", "Deny"], [false, false]),
    (.localStart, ["Allow", "Deny"], [false, false]),
    (.permission, ["Allow", "Deny"], [true, false]),
  ])
  func anApprovalCardOffersAllowThenDeny(kind: Card.Kind, labels: [String], recommended: [Bool]) {
    let item = item(kind)

    #expect(item.kind == .approval)
    #expect(item.source == .card)
    #expect(item.options.map(\.label) == labels)
    #expect(item.options.map(\.action) == [.allow, .deny])
    #expect(item.options.map(\.recommended) == recommended)
  }
}
