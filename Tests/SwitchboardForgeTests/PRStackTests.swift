import Foundation
import Testing

@testable import SwitchboardCore

private let repo = "acme/widgets"

/// Every test builds its nodes here, so a change to Node's initializer
/// changes only this function. Times are seconds since 1970. A merged or
/// closed node ends at `ended`. Its default is later than every test's
/// creation time, so the node stays the parent of the PRs that build on it.
private func node(
  _ number: Int, head: String, base: String, state: PRState = .open, draft: Bool = false, owner: String? = "acme",
  created: Int? = nil, ended: Int? = nil, in nodeRepo: String = repo
) -> PRStack.Node {
  PRStack.Node(
    repo: nodeRepo, number: number, title: "PR \(number)", url: "https://github.com/\(nodeRepo)/pull/\(number)",
    state: state, draft: draft, head: head, base: base, headOwner: owner, createdAt: iso(created ?? number),
    endedAt: state == .open ? nil : iso(ended ?? 10_000))
}

private func iso(_ seconds: Int) -> String {
  ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
}

/// A linear chain: the first PR targets base, and each later PR targets the
/// head branch of the PR before it. PR n's head branch is "b<n>".
private func chain(_ numbers: ClosedRange<Int>, on base: String = "main") -> [PRStack.Node] {
  numbers.map { n in node(n, head: "b\(n)", base: n == numbers.lowerBound ? base : "b\(n - 1)") }
}

private func build(_ current: PRStack.Node, _ nodes: [PRStack.Node], defaultBranch: String = "main") -> PRStack? {
  PRStack.build(current: current, nodes: nodes, defaultBranch: defaultBranch)
}

/// Builds the stack for the node numbered current out of nodes.
private func build(_ current: Int, _ nodes: [PRStack.Node], defaultBranch: String = "main") -> PRStack? {
  build(nodes.first { $0.number == current }!, nodes, defaultBranch: defaultBranch)
}

private func numbers(_ stack: PRStack?) -> Set<Int> {
  Set(stack?.entries.map(\.number) ?? [])
}

private func entry(_ stack: PRStack?, _ number: Int) -> PRStack.Entry? {
  stack?.entries.first { $0.number == number }
}

@Suite struct PRStackTests {
  @Suite struct WalkUp {
    @Test func baseThatAnotherPRHeadsJoinsTheStack() {
      let nodes = chain(1...2)

      #expect(numbers(build(2, nodes)) == [1, 2])
    }

    @Test func currentIndexPointsAtTheCurrentPR() {
      let stack = build(2, chain(1...2))

      #expect(stack.map { $0.entries[$0.current].number } == 2)
    }

    @Test func walkFollowsEachBaseDownToTheDefaultBranch() {
      let stack = build(4, chain(1...4))

      #expect(numbers(stack) == [1, 2, 3, 4])
      #expect(stack?.position == 4)
      #expect(stack?.count == 4)
    }

    @Test func stackBaseIsTheBottomPRsBase() {
      #expect(build(3, chain(1...3))?.base == "main")
    }

    @Test func walkStopsAtTheDefaultBranchEvenWhenAPRHeadsIt() {
      let nodes = chain(1...2) + [node(9, head: "main", base: "release")]

      #expect(numbers(build(2, nodes)) == [1, 2])
    }

    @Test func defaultBranchArgumentDecidesWhereTheWalkStops() {
      let nodes = chain(1...2) + [node(9, head: "main", base: "trunk")]

      #expect(numbers(build(2, nodes, defaultBranch: "trunk")) == [1, 2, 9])
    }

    @Test func baseThatNoPRHeadsEndsTheWalkAndBecomesTheStackBase() {
      let stack = build(2, chain(1...2, on: "develop"))

      #expect(stack?.base == "develop")
      #expect(stack?.position == 2)
    }
  }

  @Suite struct WalkDown {
    @Test func childrenJoinRecursively() {
      let stack = build(1, chain(1...4))

      #expect(numbers(stack) == [1, 2, 3, 4])
      #expect(stack?.position == 1)
      #expect(stack?.count == 4)
    }

    @Test func currentInTheMiddleSeesBothDirections() {
      let stack = build(2, chain(1...4))

      #expect(numbers(stack) == [1, 2, 3, 4])
      #expect(stack?.position == 2)
    }

    /// The walk goes down only from the current PR, so a sibling that builds
    /// on an ancestor is not part of this PR's stack.
    @Test func siblingThatBuildsOnAnAncestorIsNotInTheStack() {
      let nodes = chain(1...2) + [node(3, head: "b3", base: "b1")]

      #expect(numbers(build(2, nodes)) == [1, 2])
    }

    /// PR 4 targets h, which an open and a newer closed PR both head, so PR 4
    /// builds on the open one and the closed one is a leaf.
    @Test func childOfASharedHeadBranchBuildsOnTheOpenPR() {
      let nodes = [
        node(1, head: "b1", base: "main"), node(2, head: "h", base: "b1", created: 2),
        node(3, head: "h", base: "b1", state: .closed, created: 3), node(4, head: "b4", base: "h"),
      ]

      let stack = build(1, nodes)

      #expect(numbers(stack) == [1, 2, 4])
      #expect(stack?.entries.map(\.depth) == [0, 0, 0])
    }

    /// The closed PR 3 shares head h with the open PR 2. PR 4 therefore builds on PR 2, and PR 3's stack holds only
    /// PR 3.
    @Test func currentPRThatSharesItsHeadWithAnOpenPRHasNoChildren() {
      let nodes = [
        node(2, head: "h", base: "main"), node(3, head: "h", base: "release", state: .closed),
        node(4, head: "b4", base: "h"),
      ]

      #expect(build(3, nodes) == nil)
    }

    @Test func prWhoseHeadIsTheDefaultBranchHasNoChildren() {
      let nodes = [node(9, head: "main", base: "release"), node(1, head: "b1", base: "main")]

      #expect(build(9, nodes) == nil)
    }

    @Test func mergedChildStays() {
      let nodes = [node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", state: .merged)]

      #expect(numbers(build(1, nodes)) == [1, 2])
    }
  }

  @Suite struct Membership {
    @Test(arguments: 1...4)
    func everyPRInALinearChainSeesTheSameStack(_ current: Int) {
      let stack = build(current, chain(1...4))

      #expect(numbers(stack) == [1, 2, 3, 4])
      #expect(stack?.count == 4)
      #expect(stack?.position == current)
    }

    @Test func currentPassedInsideNodesMatchesCurrentLeftOut() {
      let nodes = chain(1...3)
      let current = nodes[1]

      let inside = build(current, nodes)
      let outside = build(current, nodes.filter { $0.number != current.number })

      #expect(inside == outside)
    }

    @Test func nodeReadTwiceAppearsOnce() {
      let nodes = chain(1...3)

      let stack = build(2, nodes + nodes)

      #expect(stack?.entries.count == 3)
      #expect(stack?.count == 3)
    }

    @Test func nodesInAnotherRepoAreLeftOutEvenWhenTheirBranchesMatch() {
      let nodes =
        chain(1...3) + [
          node(1, head: "b1", base: "main", in: "other/lib"), node(4, head: "b4", base: "b3", in: "other/lib"),
        ]

      #expect(numbers(build(2, nodes)) == [1, 2, 3])
      #expect(build(2, nodes)?.entries.allSatisfy { $0.repo == repo } == true)
    }

    @Test func nodesOnUnrelatedBranchesAreLeftOut() {
      let nodes = chain(1...2) + [node(7, head: "x7", base: "main"), node(8, head: "x8", base: "x7")]

      #expect(numbers(build(2, nodes)) == [1, 2])
    }
  }

  @Suite struct Entries {
    @Test func builderLeavesEverySessionNil() {
      let stack = build(2, chain(1...4))

      #expect(stack?.entries.allSatisfy { $0.session == nil } == true)
    }

    @Test func entryCopiesTheNodesFields() {
      let nodes = [node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", draft: true)]

      let child = entry(build(1, nodes), 2)

      #expect(child?.repo == repo)
      #expect(child?.title == "PR 2")
      #expect(child?.url == "https://github.com/acme/widgets/pull/2")
      #expect(child?.state == .open)
      #expect(child?.draft == true)
    }

    @Test func linearChainIndentsNoRow() {
      let stack = build(2, chain(1...4))

      #expect(stack?.entries.allSatisfy { $0.depth == 0 } == true)
    }
  }

  @Suite struct MergedAndClosed {
    @Test func mergedPRInTheMiddleWhoseBranchStillExistsStays() {
      let nodes = [
        node(1, head: "b1", base: "main", state: .merged), node(2, head: "b2", base: "b1"),
        node(3, head: "b3", base: "b2"),
      ]

      let stack = build(3, nodes)

      #expect(numbers(stack) == [1, 2, 3])
      #expect(entry(stack, 1)?.state == .merged)
    }

    /// GitHub retargets B to main after A merges and its branch goes away.
    @Test(arguments: [2, 3])
    func retargetedStackLeavesTheMergedPROut(_ current: Int) {
      let nodes = [
        node(1, head: "b1", base: "main", state: .merged), node(2, head: "b2", base: "main"),
        node(3, head: "b3", base: "b2"),
      ]

      #expect(numbers(build(current, nodes)) == [2, 3])
    }

    @Test(arguments: [1, 3])
    func closedPRInTheMiddleWithAnOpenPRAboveStays(_ current: Int) {
      let nodes = [
        node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", state: .closed),
        node(3, head: "b3", base: "b2"),
      ]

      let stack = build(current, nodes)

      #expect(numbers(stack) == [1, 2, 3])
      #expect(entry(stack, 2)?.state == .closed)
    }

    @Test func closedPRWithAMergedPRAboveStays() {
      let nodes = [
        node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", state: .closed),
        node(3, head: "b3", base: "b2", state: .merged),
      ]

      #expect(numbers(build(1, nodes)) == [1, 2, 3])
    }

    @Test func closedLeafIsDropped() {
      let nodes = [
        node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1"),
        node(3, head: "b3", base: "b2", state: .closed),
      ]

      #expect(numbers(build(1, nodes)) == [1, 2])
    }

    @Test func closedLeafAloneAboveTheCurrentPRGivesNil() {
      let nodes = [node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", state: .closed)]

      #expect(build(1, nodes) == nil)
    }

    @Test func closedChainWithNothingOpenOrMergedAboveIsDropped() {
      let nodes = [
        node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", state: .closed),
        node(3, head: "b3", base: "b2", state: .closed),
      ]

      #expect(build(1, nodes) == nil)
    }

    @Test func closedChainUnderAnOpenPRStays() {
      let nodes = [
        node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", state: .closed),
        node(3, head: "b3", base: "b2", state: .closed), node(4, head: "b4", base: "b3"),
      ]

      #expect(numbers(build(1, nodes)) == [1, 2, 3, 4])
    }

    @Test func closedCurrentPRStaysWhenNothingBuildsOnIt() {
      let nodes = [
        node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", state: .closed),
        node(3, head: "b3", base: "b2", state: .closed),
      ]
      let stack = build(2, nodes)

      #expect(stack?.entries.map(\.number) == [1, 2])
      #expect(stack.map { $0.entries[$0.current].number } == 2)
      #expect(stack?.position == 2)
      #expect(stack?.count == 2)
      #expect(stack?.line() == "2 of 2 (#1 open, #2 closed <)")
    }
  }

  /// 1 on main. 2 and 3 both build on 1. 4 builds on 2.
  @Suite struct FanOut {
    let nodes = [
      node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1"), node(3, head: "b3", base: "b1"),
      node(4, head: "b4", base: "b2"),
    ]

    @Test func countIncludesEveryRowOfTheTree() {
      let stack = build(1, nodes)

      #expect(numbers(stack) == [1, 2, 3, 4])
      #expect(stack?.count == 4)
      #expect(stack?.position == 1)
    }

    @Test func positionCountsThePRsOwnChain() {
      let stack = build(4, nodes)

      #expect(numbers(stack) == [1, 2, 4])
      #expect(stack?.position == 3)
      #expect(stack?.count == 3)
    }

    @Test func branchingRowIsIndented() {
      let stack = build(1, nodes)

      #expect(entry(stack, 1)?.depth == 0)
      #expect(stack?.entries.contains { $0.depth > 0 } == true)
    }

    @Test func prOnTopOfABranchKeepsItsBranchsDepth() {
      let stack = build(1, nodes)

      #expect(entry(stack, 4)?.depth == entry(stack, 2)?.depth)
    }

    @Test func treeIsListedDepthFirst() throws {
      let order = try #require(build(1, nodes)).entries.map(\.number)
      let two = try #require(order.firstIndex(of: 2))
      let four = try #require(order.firstIndex(of: 4))

      #expect(abs(two - four) == 1)
    }
  }

  /// The current PR 10 targets "x". The other nodes head "x".
  @Suite struct SharedHeadBranch {
    let current = node(10, head: "p", base: "x")

    @Test func openPRBeatsANewerClosedPR() {
      let nodes = [
        node(1, head: "x", base: "main", created: 1), node(2, head: "x", base: "main", state: .closed, created: 2),
      ]

      #expect(numbers(build(current, nodes)) == [1, 10])
    }

    @Test func openPRBeatsANewerMergedPR() {
      let nodes = [
        node(1, head: "x", base: "main", created: 1), node(2, head: "x", base: "main", state: .merged, created: 2),
      ]

      #expect(numbers(build(current, nodes)) == [1, 10])
    }

    @Test func newestOpenPRWins() {
      let nodes = [node(1, head: "x", base: "main", created: 1), node(2, head: "x", base: "main", created: 2)]

      #expect(numbers(build(current, nodes)) == [2, 10])
    }

    @Test func newestWinsByCreationTimeNotNumber() {
      let nodes = [node(1, head: "x", base: "main", created: 50), node(2, head: "x", base: "main", created: 5)]

      #expect(numbers(build(current, nodes)) == [1, 10])
    }

    @Test func newestWinsWhenNoneIsOpen() {
      let nodes = [
        node(1, head: "x", base: "main", state: .merged, created: 1),
        node(2, head: "x", base: "main", state: .merged, created: 2),
      ]

      #expect(numbers(build(current, nodes)) == [2, 10])
    }

    @Test func losingPRsParentsStayOut() {
      let nodes = [
        node(1, head: "x", base: "main", created: 1), node(2, head: "x", base: "y", state: .closed, created: 2),
        node(3, head: "y", base: "main"),
      ]

      #expect(numbers(build(current, nodes)) == [1, 10])
    }
  }

  /// A base branch lives in the base repo, so a PR whose head is in a fork
  /// can't be the PR that a base names.
  @Suite struct ForkParent {
    let current = node(10, head: "p", base: "x")
    let child = node(11, head: "q", base: "p")

    @Test func forkPRIsNotAParent() {
      let fork = node(1, head: "x", base: "main", owner: "mallory")

      #expect(build(current, [fork]) == nil)
    }

    @Test func forkPRIsNotAParentAndTheBaseStaysTheCurrentPRsBase() {
      let fork = node(1, head: "x", base: "main", owner: "mallory")

      let stack = build(current, [fork, child])

      #expect(numbers(stack) == [10, 11])
      #expect(stack?.base == "x")
    }

    @Test func newerOpenForkPRLosesToAnOlderMergedBaseRepoPR() {
      let nodes = [
        node(1, head: "x", base: "main", state: .merged, created: 1),
        node(2, head: "x", base: "main", owner: "mallory", created: 2),
      ]

      #expect(numbers(build(current, nodes)) == [1, 10])
    }

    /// GitHub logins ignore case.
    @Test func ownerThatDiffersOnlyInCaseIsTheBaseRepo() {
      let parent = node(1, head: "x", base: "main", owner: "ACME")

      #expect(numbers(build(current, [parent])) == [1, 10])
    }

    /// GitHub gives no owner for a deleted fork.
    @Test func prWithNoHeadOwnerIsNotAParent() {
      let orphan = node(1, head: "x", base: "main", owner: nil)

      #expect(build(current, [orphan]) == nil)
    }

    @Test func childFromAForkJoins() {
      let nodes = [node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", owner: "mallory")]

      #expect(numbers(build(1, nodes)) == [1, 2])
    }

    /// PR 3 targets the base repo's branch b2, not the fork's, so PR 2 is
    /// not its parent.
    @Test func walkDownDoesNotContinueFromAForkChildsHead() {
      let nodes = [
        node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", owner: "mallory"),
        node(3, head: "b3", base: "b2"),
      ]

      #expect(numbers(build(1, nodes)) == [1, 2])
    }

    @Test func prThatTargetsAForkPRsHeadNameSeesNoParent() {
      let nodes = [
        node(1, head: "b1", base: "main"), node(2, head: "b2", base: "b1", owner: "mallory"),
        node(3, head: "b3", base: "b2"),
      ]

      #expect(build(3, nodes) == nil)
    }

    @Test func currentPRFromAForkHasNoChildren() {
      let nodes = [node(1, head: "b1", base: "main", owner: "mallory"), node(2, head: "b2", base: "b1")]

      #expect(build(1, nodes) == nil)
    }
  }

  @Suite struct Bounds {
    @Test(.timeLimit(.minutes(1))) func twoPRsBasedOnEachOtherAppearOnce() {
      let nodes = [node(1, head: "x", base: "y"), node(2, head: "y", base: "x")]

      let stack = build(1, nodes)

      #expect(numbers(stack) == [1, 2])
      #expect(stack?.entries.count == 2)
      #expect(stack?.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func threePRCycleListsEachOnce() {
      let nodes = [node(1, head: "x", base: "z"), node(2, head: "y", base: "x"), node(3, head: "z", base: "y")]

      let stack = build(2, nodes)

      #expect(numbers(stack) == [1, 2, 3])
      #expect(stack?.entries.count == 3)
    }

    @Test(.timeLimit(.minutes(1))) func prBasedOnItsOwnHeadGivesNil() {
      let nodes = [node(1, head: "x", base: "x")]

      #expect(build(1, nodes) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func walkUpStopsAfterTenPRs() {
      let stack = build(16, chain(1...16))

      #expect(numbers(stack) == Set(6...16))
      #expect(stack?.position == 11)
    }

    @Test(.timeLimit(.minutes(1))) func walkDownStopsAfterTenPRs() {
      let stack = build(1, chain(1...16))

      #expect(numbers(stack) == Set(1...11))
      #expect(stack?.count == 11)
    }

    /// PRs 2 to 10 and the closed PR 11 fill the ten places above PR 1, so
    /// the cap cuts PR 12, the only PR that builds on PR 11.
    @Test(.timeLimit(.minutes(1))) func capThatCutsAClosedPRsOnlyChildDropsTheClosedPR() {
      let nodes =
        [node(1, head: "b1", base: "main")] + (2...10).map { node($0, head: "b\($0)", base: "b1") }
        + [node(11, head: "b11", base: "b1", state: .closed), node(12, head: "b12", base: "b11")]

      let stack = build(1, nodes)

      #expect(numbers(stack) == Set(1...10))
      #expect(stack?.count == 10)
    }

    /// PR 1 has 11 children on b1, and PR 13 builds on PR 2.
    @Test(.timeLimit(.minutes(1))) func wideFanOutKeepsTheNearestPRs() {
      let nodes =
        [node(1, head: "b1", base: "main")] + (2...12).map { node($0, head: "b\($0)", base: "b1") }
        + [node(13, head: "b13", base: "b2")]

      let stack = build(1, nodes)

      #expect(numbers(stack) == Set(1...11))
      #expect(stack?.count == 11)
    }

    @Test(.timeLimit(.minutes(1))) func eachDirectionHasItsOwnCap() {
      let stack = build(16, chain(1...31))

      #expect(stack?.count == 21)
      #expect(stack?.position == 11)
    }
  }

  /// A PR that merged or closed before a PR was created is not that PR's parent. An old release PR from develop
  /// into main heads develop, but a feature PR into develop does not build on it.
  @Suite struct EndedParent {
    let feature = node(5, head: "feat", base: "develop", created: 100)

    @Test(arguments: [PRState.merged, .closed])
    func prThatEndedBeforeTheChildWasCreatedIsNotAParent(_ state: PRState) {
      let release = node(1, head: "develop", base: "main", state: state, created: 1, ended: 50)

      #expect(build(feature, [release]) == nil)
    }

    @Test(arguments: [PRState.merged, .closed])
    func prThatEndedAfterTheChildWasCreatedStaysAParent(_ state: PRState) {
      let parent = node(1, head: "develop", base: "main", state: state, created: 1, ended: 150)
      let stack = build(feature, [parent, node(6, head: "top", base: "feat", created: 120)])

      #expect(stack?.entries.map(\.number) == [1, 5, 6])
    }

    @Test func prThatEndedWhenTheChildWasCreatedIsNotAParent() {
      let release = node(1, head: "develop", base: "main", state: .merged, created: 1, ended: 100)

      #expect(build(feature, [release]) == nil)
    }

    @Test func openPRCreatedBeforeTheChildStaysAParent() {
      let parent = node(1, head: "develop", base: "main", created: 1)

      #expect(numbers(build(feature, [parent])) == [1, 5])
    }

    @Test func mergedPRWithNoEndTimeIsNotAParent() {
      var release = node(1, head: "develop", base: "main", state: .merged, created: 1)
      release.endedAt = nil

      #expect(build(feature, [release]) == nil)
    }

    @Test func childWithNoCreationTimeHasNoEndedParent() {
      var child = feature
      child.createdAt = ""
      let parent = node(1, head: "develop", base: "main", state: .merged, created: 1, ended: 150)

      #expect(build(child, [parent]) == nil)
    }

    /// The newer PR on develop merged before the feature PR was created, so the older one that merged later wins.
    @Test func newerPRThatEndedBeforeTheChildLosesToAnOlderOneThatEndedAfter() {
      let nodes = [
        node(1, head: "develop", base: "main", state: .merged, created: 1, ended: 150),
        node(2, head: "develop", base: "main", state: .merged, created: 2, ended: 50),
      ]

      #expect(numbers(build(feature, nodes)) == [1, 5])
    }

    /// The walk down uses the same rule, so the old release PR's stack holds no feature PR.
    @Test func currentPRThatEndedBeforeAChildWasCreatedHasNoChildren() {
      let release = node(1, head: "develop", base: "main", state: .merged, created: 1, ended: 50)

      #expect(build(release, [feature]) == nil)
    }

    @Test func currentPRThatEndedAfterAChildWasCreatedKeepsTheChild() {
      let release = node(1, head: "develop", base: "main", state: .merged, created: 1, ended: 150)

      #expect(numbers(build(release, [feature])) == [1, 5])
    }
  }

  @Suite struct NoStack {
    @Test func singlePROnTheDefaultBranchGivesNil() {
      #expect(build(1, chain(1...1)) == nil)
    }

    @Test func prOnABranchThatNoPRHeadsWithNoChildrenGivesNil() {
      #expect(build(1, chain(1...1, on: "develop")) == nil)
    }

    @Test func prOnABranchThatNoPRHeadsWithAChildGivesAStack() {
      let stack = build(1, chain(1...2, on: "develop"))

      #expect(numbers(stack) == [1, 2])
      #expect(stack?.base == "develop")
    }

    @Test func noNodesGivesNil() {
      #expect(build(node(1, head: "b1", base: "main"), []) == nil)
    }
  }

  /// 101 merged on main, 102 on 101, 103 on 102, and 104 a draft on 103.
  @Suite struct Line {
    func nodes(bottom: PRState = .merged) -> [PRStack.Node] {
      [
        node(101, head: "f1", base: "main", state: bottom), node(102, head: "f2", base: "f1"),
        node(103, head: "f3", base: "f2"), node(104, head: "f4", base: "f3", draft: true),
      ]
    }

    func stack(current: Int, bottom: PRState = .merged, session: String? = nil) throws -> PRStack {
      var stack = try #require(build(current, nodes(bottom: bottom)))
      let i = try #require(stack.entries.firstIndex { $0.number == 103 })
      stack.entries[i].session = session
      return stack
    }

    @Test func lineListsEachPRFromTheBottomAndMarksTheCurrentOne() throws {
      let stack = try stack(current: 102, session: "s3")

      #expect(stack.line() == "2 of 4 (#101 merged, #102 open <, #103 open (session s3), #104 draft)")
    }

    @Test func currentDraftAtTheTopIsMarked() throws {
      let stack = try stack(current: 104)

      #expect(stack.line() == "4 of 4 (#101 merged, #102 open, #103 open, #104 draft <)")
    }

    @Test func closedPRShowsClosed() throws {
      let stack = try stack(current: 102, bottom: .closed)

      #expect(stack.line() == "2 of 4 (#101 closed, #102 open <, #103 open, #104 draft)")
    }
  }

  @Suite struct Coding {
    @Test func stackSurvivesAJSONRoundTrip() throws {
      var stack = try #require(build(2, chain(1...3)))
      stack.entries[0].session = "s3"

      let data = try JSONEncoder().encode(stack)

      #expect(try JSONDecoder().decode(PRStack.self, from: data) == stack)
    }
  }
}
