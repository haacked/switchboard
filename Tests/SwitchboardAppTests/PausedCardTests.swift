import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A paused session's Board card draws in gray: gray text, and a gray fill and edge.
@Suite struct PausedCardTests {
  static func card(paused: Bool, state: AttentionState = .waiting) -> SessionSummary {
    var s = needsItem("s1", state: state)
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

  /// A paused session whose reminder is due is in Needs you, so the state can be any.
  @Test(arguments: AttentionState.allCases, [true, false])
  func onlyAPausedCardIsTintedGrayInPlaceOfItsStateColor(state: AttentionState, paused: Bool) {
    #expect(Self.card(paused: paused, state: state).boardCardTint == (paused ? Hue.gray : state.color))
  }
}
