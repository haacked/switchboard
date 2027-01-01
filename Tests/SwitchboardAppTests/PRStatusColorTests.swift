import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@Suite struct BoardCardPRNumbers {
  /// The selection color of the system's default blue accent, in light mode.
  static let selection = RGB(hex: 0x0064e1)

  @Test func aCardThatIsNotEmphasizedDrawsGray() {
    #expect(BoardCard.prNumberColor(emphasized: false) == Ink.secondary)
  }

  @Test(arguments: Mode.allCases)
  func anEmphasizedCardDrawsAColorThatIsReadableOnTheSelection(mode: Mode) {
    let ratio = RGB(BoardCard.prNumberColor(emphasized: true), in: mode).contrast(with: Self.selection)

    #expect(ratio >= 4.5, "in \(mode) the contrast is \(ratio)")
  }
}

@Suite struct BoardCardMergeNotes {
  @Test func aCardThatIsNotEmphasizedDrawsTheFailedTone() {
    #expect(MergeNote.color(emphasized: false) == ProblemTone.failed.text)
  }

  @Test(arguments: Mode.allCases)
  func anEmphasizedCardDrawsAColorThatIsReadableOnTheSelection(mode: Mode) {
    let ratio = RGB(MergeNote.color(emphasized: true), in: mode).contrast(with: BoardCardPRNumbers.selection)

    #expect(ratio >= 4.5, "in \(mode) the contrast is \(ratio)")
  }
}

@Suite struct QueueBadgeColors {
  // nil is GitHub's merge queue.
  @Test(arguments: [
    (TrunkQueueState?.some(.submitted), Hue.purple), (.pending, Hue.purple), (.testing, Hue.purple),
    (.queued, Hue.purple), (.merged, Hue.purple), (.unknown, Hue.purple), (nil, Hue.purple), (.passed, Hue.greenText),
    (.failing, ProblemTone.failed.text), (.removed, ProblemTone.failed.text),
  ])
  func tintsTheQueueState(_ queue: TrunkQueueState?, _ color: Color) {
    #expect(QueueBadge.color(for: queue) == color)
  }
}

@Suite struct PRTooltips {
  func summary(queue: TrunkQueueState? = nil, inMergeQueue: Bool? = nil) -> PRSummary {
    var pr = PRSummary(PullRequest(id: "PR_42", number: 42, url: "https://github.com/o/r/pull/42", repo: "o/r"))
    pr.title = "Fix"
    pr.status = .approved
    pr.queue = queue
    pr.inMergeQueue = inMergeQueue
    return pr
  }

  @Test func endsTheReviewStateWithTheQueuePhrase() {
    #expect(summary(queue: .testing).tooltip == "Approved, Trunk testing · o/r: Fix")
    #expect(summary(inMergeQueue: true).tooltip == "Approved, in the merge queue · o/r: Fix")
  }

  @Test func showsOnlyTheReviewStateOutsideAQueue() {
    #expect(summary().tooltip == "Approved · o/r: Fix")
  }
}
