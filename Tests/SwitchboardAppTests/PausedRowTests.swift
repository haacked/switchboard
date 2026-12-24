import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// What a paused session's sidebar row shows.
@MainActor
@Suite struct PausedRowTests {
  /// 2027-01-15 08:00 UTC.
  static let end: Int64 = 1_800_000_000_000
  static let markLabel = "Paused until \(Wait.formatTime(end))"

  static func row(_ s: SessionSummary) -> HostedView {
    HostedView(SessionRow(session: s, activeAccount: ClaudeAccount.defaultFolder).environmentObject(offlineModel()))
  }

  /// A label with text and an icon is a static text whose accessibility label is its value.
  static func shows(_ label: String, in hosted: HostedView) -> Bool {
    hosted.elements.contains { $0.label == label } || !hosted.staticTexts(label).isEmpty
  }

  @Test func aDateConditionShowsWhenThePauseEnds() {
    let s = pausedItem("a", until: Wait(id: "w1", kind: .date, until: Self.end, created: 0))

    #expect(Self.shows(Self.markLabel, in: Self.row(s)))
  }

  /// A manual wait's `until` is a recheck time, not the time that the pause ends.
  @Test(arguments: [Wait.Kind.merge, .session, .manual])
  func aConditionThatIsNotADateShowsNoEndTime(_ kind: Wait.Kind) {
    let s = pausedItem("a", until: Wait(id: "w1", kind: kind, until: Self.end, created: 0))

    #expect(!Self.shows(Self.markLabel, in: Self.row(s)))
  }

  @Test(arguments: [AttentionState.needsYou, .done])
  func aPausedSessionInAnotherGroupKeepsThePauseIcon(_ state: AttentionState) {
    #expect(Self.shows("Paused", in: Self.row(pausedItem("a", state: state, woke: "CI failed"))))
  }
}
