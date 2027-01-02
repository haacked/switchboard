import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

@MainActor
@Suite struct BoardCardTests {
  let model = offlineModel()

  nonisolated static let widths = Array(stride(from: CGFloat(60), through: 320, by: 1))
  /// In seconds: each side of every point where the age gains a digit or changes its unit, up to 99 days.
  nonisolated static let ages: [Int64] = [
    0, 9, 10, 40, 41, 59, 60, 540, 600, 3540, 3600, 32400, 36000, 82800, 86400, 777_600, 864_000, 8_553_600,
  ]

  /// The card's height at each of `widths`. A card on the Board shows its age after its column, and any other card
  /// shows it last.
  private func heights(ofACardAged seconds: Int64, onTheBoard: Bool) -> [CGFloat] {
    var s = needsItem("a", state: .waiting)
    // Half a second more keeps the age that the card reads from changing before the card is measured.
    let since = nowMs() - seconds * 1000 - 500
    if onTheBoard { s.board = BoardPlacement(column: .waiting, since: since) } else { s.since = since }
    let host = NSHostingController(rootView: BoardCard(session: s).environmentObject(model))
    return Self.widths.map { host.sizeThatFits(in: CGSize(width: $0, height: .greatestFiniteMagnitude)).height }
  }

  /// A card that grows moves the cards below it, and an age changes every second.
  @Test(arguments: ages, [true, false])
  func aCardKeepsItsHeightAsItsAgeTicks(seconds: Int64, onTheBoard: Bool) {
    let atFortySeconds = heights(ofACardAged: 40, onTheBoard: onTheBoard)

    let changed = zip(Self.widths, zip(heights(ofACardAged: seconds, onTheBoard: onTheBoard), atFortySeconds))
      .filter { $0.1.0 != $0.1.1 }.map(\.0)

    #expect(changed.isEmpty)
    // The status line wraps within these widths, so the row compares cards of one line and of two.
    #expect(Set(atFortySeconds).count > 1)
  }

  /// The buttons lie over the card's lower corner, so a line that ran under them would keep the card's height.
  @Test func theStatusLineWrapsBeforeTheButtonsInTheCorner() {
    func heights(notes: [Note]) -> [CGFloat] {
      var s = needsItem("a", state: .waiting)
      s.since = nowMs() - 40_500
      s.notes = notes
      return stride(from: CGFloat(100), through: 200, by: 5).map { width in
        let host = NSHostingView(rootView: BoardCard(session: s).environmentObject(model).frame(width: width))
        host.layoutSubtreeIfNeeded()
        // The card learns the width of its buttons after its first layout.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        return host.fittingSize.height
      }
    }

    let plain = heights(notes: [])
    let withButton = heights(notes: [noteFixture("n1", "Ask about the coupon table")])

    #expect(zip(withButton, plain).allSatisfy { $0 >= $1 })
    #expect(zip(withButton, plain).contains { $0 > $1 }, "\(plain) \(withButton)")
  }
}
