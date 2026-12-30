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
