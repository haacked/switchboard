import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

@MainActor
@Suite struct BoardCardTests {
  let model = offlineModel()

  private func height(ofACardWaiting ms: Int64, offered width: CGFloat) -> CGFloat {
    var s = needsItem("a", state: .waiting)
    s.board = BoardPlacement(column: .waiting, since: nowMs() - ms)
    let card = BoardCard(session: s).environmentObject(model)
    return NSHostingController(rootView: card)
      .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
  }

  /// "1" is the narrowest proportional digit, so a line that wraps at "40s" can fit at "41s".
  @Test func aCardKeepsItsHeightAsItsAgeTicks() {
    let changed = stride(from: CGFloat(100), through: 320, by: 1).filter {
      height(ofACardWaiting: 40_500, offered: $0) != height(ofACardWaiting: 41_500, offered: $0)
    }

    #expect(changed.isEmpty)
  }
}
