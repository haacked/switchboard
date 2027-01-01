import Testing

@testable import SwitchboardService

/// `CoderList.claim` gives out the one background read of `coder list`.
@Suite struct CoderListClaimTests {
  private static let now: Int64 = 100_000

  enum LastRead: CaseIterable {
    case none, stale, fresh

    var read: CoderList.Read? {
      switch self {
      case .none: nil
      case .stale: CoderList.Read(at: now - 30_000, ended: now - 1_000)
      case .fresh: CoderList.Read(at: now - 29_999, ended: now - 29_999)
      }
    }
  }

  /// `unlessFresh` is whether the caller passes `unlessFreshAt`.
  @Test(
    arguments: [
      (.none, false, true, true), (.stale, false, true, true), (.fresh, false, true, false),
      (.none, false, false, true), (.stale, false, false, true), (.fresh, false, false, true),
      (.none, true, true, false), (.stale, true, true, false), (.fresh, true, true, false),
      (.none, true, false, false), (.stale, true, false, false), (.fresh, true, false, false),
    ] as [(LastRead, Bool, Bool, Bool)])
  func claimsOnlyWithNoOtherClaimAndNoFreshRead(last: LastRead, claimed: Bool, unlessFresh: Bool, claims: Bool) {
    let list = CoderList()
    if claimed { #expect(list.claim()) }
    if let read = last.read { list.keep(read) }

    #expect(list.claim(unlessFreshAt: unlessFresh ? Self.now : nil) == claims)
  }

  @Test func aReleasedClaimCanBeTakenAgain() {
    let list = CoderList()
    #expect(list.claim())
    #expect(!list.claim())

    list.release()

    #expect(list.claim())
  }
}
