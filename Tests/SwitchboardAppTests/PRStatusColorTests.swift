import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@Suite struct BoardCardMergeNotes {
  @Test func aCardThatIsNotSelectedDrawsTheFailedTone() {
    #expect(MergeNote.color(selected: false) == ProblemTone.failed.text)
  }

  @Test(arguments: Mode.allCases)
  func aSelectedCardDrawsAColorThatIsReadableOnTheSelection(mode: Mode) {
    let ratio = RGB(MergeNote.color(selected: true), in: mode).contrast(with: RGB(Surface.selection, in: mode))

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
