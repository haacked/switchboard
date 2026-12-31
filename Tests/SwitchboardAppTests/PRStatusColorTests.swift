import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@Suite struct PRStatusColors {
  // The switch has no default, so a new PRStatus case fails to build until it gets a color here.
  func expected(_ status: PRStatus) -> Color {
    switch status {
    case .approved: Hue.greenText
    case .changesRequested: ProblemTone.failed.text
    case .reviewRequired, .notApproved: Hue.blue
    case .merged: Hue.purple
    case .draft, .closed: Hue.gray
    }
  }

  @Test(arguments: PRStatus.allCases)
  func mapsToItsColor(status: PRStatus) {
    #expect(status.color == expected(status))
  }

  @Test func reviewStatesAreNotTheNeedsYouColor() {
    for status in PRStatus.allCases {
      #expect(status.color != AttentionState.needsYou.color)
    }
  }
}

@Suite struct BoardCardPRNumbers {
  /// The selection color of the system's default blue accent, in light mode.
  static let selection = RGB(hex: 0x0064e1)

  @Test(arguments: PRStatus.allCases)
  func aCardThatIsNotEmphasizedDrawsThePRStatesColor(status: PRStatus) {
    #expect(BoardCard.prNumberColor(status, emphasized: false) == status.color)
  }

  @Test(arguments: PRStatus.allCases, Mode.allCases)
  func anEmphasizedCardDrawsAColorThatIsReadableOnTheSelection(status: PRStatus, mode: Mode) {
    let ratio = RGB(BoardCard.prNumberColor(status, emphasized: true), in: mode).contrast(with: Self.selection)

    #expect(ratio >= 4.5, "\(status.rawValue) in \(mode) has contrast \(ratio)")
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
    (TrunkQueueState?.some(.submitted), PRStatus.merged), (.pending, .merged), (.testing, .merged), (.queued, .merged),
    (.merged, .merged), (.unknown, .merged), (nil, .merged), (.passed, .approved), (.failing, .changesRequested),
    (.removed, .changesRequested),
  ])
  func tintsTheQueueState(_ queue: TrunkQueueState?, _ status: PRStatus) {
    #expect(QueueBadge.color(for: queue) == status.color)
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
