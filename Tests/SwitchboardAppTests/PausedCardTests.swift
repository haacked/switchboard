import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A paused session's Board card draws in gray: gray text, and a gray fill and edge.
@Suite struct PausedCardTests {
  static func card(paused: Bool) -> SessionSummary {
    var s = needsItem("s1", state: .waiting)
    if paused { s.pause = Pause(by: .you, since: 0) }
    return s
  }

  /// `TextContrast` checks that `Ink.secondary` is readable.
  @Test func aPausedCardDrawsItsTextInTheSecondaryInk() {
    #expect(Self.card(paused: true).boardCardInk == Ink.secondary)
  }

  @Test func anUnpausedCardDrawsItsTextInThePrimaryInk() {
    #expect(Self.card(paused: false).boardCardInk == Ink.primary)
  }

  @Test func aPausedCardIsTintedGray() {
    #expect(Self.card(paused: true).boardCardTint == Hue.gray)
  }

  @Test func anUnpausedCardKeepsItsStateColor() {
    #expect(Self.card(paused: false).boardCardTint == AttentionState.waiting.color)
  }
}
