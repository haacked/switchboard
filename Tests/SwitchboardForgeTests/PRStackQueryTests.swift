import Foundation
import Testing

@testable import SwitchboardCore

/// One node of a stack read's pullRequests, with the fields that `GitHub.stackQuery` selects.
private func stackPull(
  _ number: Int, head: String, base: String, state: String = "OPEN", draft: Bool = false, owner: String? = "acme",
  createdAt: String = "2026-11-01T00:00:00Z", mergedAt: String? = nil, closedAt: String? = nil
) -> JSON {
  [
    "number": .number(Double(number)), "title": .string("PR \(number)"),
    "url": .string("https://github.com/acme/widgets/pull/\(number)"), "state": .string(state), "isDraft": .bool(draft),
    "createdAt": .string(createdAt), "mergedAt": mergedAt.map(JSON.string) ?? .null,
    "closedAt": closedAt.map(JSON.string) ?? .null, "headRefName": .string(head), "baseRefName": .string(base),
    "headRepositoryOwner": owner.map { ["login": .string($0)] } ?? .null,
  ]
}

private func connection(_ pulls: [JSON]) -> JSON { ["pullRequests": ["nodes": .array(pulls)]] }

/// The node that `stackPull` describes, as `GitHub.parseStack` should give it.
private func expectedNode(
  _ number: Int, repo: String = "acme/widgets", head: String, base: String, state: PRState = .open,
  draft: Bool = false, owner: String? = "acme", createdAt: String = "2026-11-01T00:00:00Z", endedAt: String? = nil
) -> PRStack.Node {
  PRStack.Node(
    repo: repo, number: number, title: "PR \(number)", url: "https://github.com/acme/widgets/pull/\(number)",
    state: state, draft: draft, head: head, base: base, headOwner: owner, createdAt: createdAt, endedAt: endedAt)
}

/// `GitHub.stackQuery` and `GitHub.parseStack`: the reads of a stack walk. An up read asks for the PRs whose head
/// is a branch. A down read asks for the PRs whose base is a branch.
@Suite struct PRStackQueryTests {
  static let reads: [StackRead] = [
    .up(repo: "acme/widgets", branch: "feat/base"),
    .down(repo: "acme/widgets", branch: "feat/top"),
    .up(repo: "other-owner/gadget-repo", branch: "fix/thing"),
  ]

  /// The nodes that `parseStack` gives each read of a response with `data`.
  func parsed(_ data: JSON, _ reads: [StackRead] = Self.reads) -> [StackRead: [PRStack.Node]] {
    GitHub.parseStack(["data": data], reads)
  }

  // MARK: Query

  @Test func variablesCarryEachReadsValues() {
    let (_, variables) = GitHub.stackQuery(Self.reads)

    #expect(
      variables == [
        "o0": "acme", "n0": "widgets", "b0": "feat/base",
        "o1": "acme", "n1": "widgets", "b1": "feat/top",
        "o2": "other-owner", "n2": "gadget-repo", "b2": "fix/thing",
      ])
  }

  @Test(arguments: [
    "$o0:String!", "$n0:String!", "$b0:String!", "$o1:String!", "$n1:String!", "$b1:String!", "$o2:String!",
    "$n2:String!", "$b2:String!",
  ])
  func queryDeclaresEachVariablesType(_ declaration: String) {
    let (query, _) = GitHub.stackQuery(Self.reads)

    #expect(compact(query).contains(declaration))
  }

  @Test(arguments: [
    ("q0:repository(", ["owner:$o0", "name:$n0"]),
    ("q1:repository(", ["owner:$o1", "name:$n1"]),
    ("q2:repository(", ["owner:$o2", "name:$n2"]),
  ])
  func queryAliasesARepositoryPerRead(_ alias: String, _ arguments: [String]) {
    let text = compact(GitHub.stackQuery(Self.reads).query)

    #expect(text.contains(alias))
    for argument in arguments { #expect(text.contains(argument)) }
  }

  /// The client adds each response's cost to the usage, so the query asks for it.
  @Test func queryAsksForItsCost() {
    #expect(compact(GitHub.stackQuery(Self.reads).query).contains("rateLimit{cost}"))
  }

  static let selection =
    "{nodes{numbertitleurlstateisDraftcreatedAtmergedAtclosedAtheadRefNamebaseRefNameheadRepositoryOwner{login}}}"

  @Test(arguments: ["$b0", "$b2"])
  func upReadAsksForTheNewestFivePRsWhoseHeadIsTheBranch(_ branch: String) {
    let text = compact(GitHub.stackQuery(Self.reads).query)

    #expect(
      text.contains(
        "pullRequests(headRefName:\(branch),first:5,orderBy:{field:CREATED_AT,direction:DESC})" + Self.selection))
  }

  @Test func downReadAsksForTenPRsInEveryStateWhoseBaseIsTheBranch() {
    let text = compact(GitHub.stackQuery(Self.reads).query)

    #expect(text.contains("pullRequests(baseRefName:$b1,first:10,states:[OPEN,MERGED,CLOSED])" + Self.selection))
  }

  @Test func upReadNeverAsksByBaseAndDownReadNeverAsksByHead() {
    let text = compact(GitHub.stackQuery(Self.reads).query)

    #expect(!text.contains("baseRefName:$b0"))
    #expect(!text.contains("headRefName:$b1"))
  }

  @Test(arguments: ["acme", "widgets", "feat/base", "feat/top", "other-owner", "gadget-repo", "fix/thing"])
  func queryTextHoldsNoReadValue(_ value: String) {
    let (query, _) = GitHub.stackQuery(Self.reads)

    #expect(!query.contains(value))
  }

  @Test(arguments: [#"a"b"#, "fix/a}b", #"x") { id } evil: viewer { login } #"#, #"feat/"quoted""#, #""}"#])
  func branchNameThatCouldEndAStringNeverReachesTheQueryText(_ branch: String) {
    let reads: [StackRead] = [.up(repo: "acme/widgets", branch: branch), .down(repo: "acme/widgets", branch: branch)]

    let (query, variables) = GitHub.stackQuery(reads)

    #expect(!query.contains(branch))
    #expect(!query.contains("\""))
    #expect(variables["b0"]?.string == branch)
    #expect(variables["b1"]?.string == branch)
  }

  // MARK: Parse

  @Test func upReadGivesEachPRWithEveryField() {
    let data: JSON = ["q0": connection([stackPull(101, head: "feat/base", base: "main")])]

    let found = parsed(data, [Self.reads[0]])

    #expect(found[Self.reads[0]] == [expectedNode(101, head: "feat/base", base: "main")])
  }

  @Test func downReadGivesEveryChildInItsState() {
    let data: JSON = [
      "q0": connection([
        stackPull(103, head: "feat/c", base: "feat/top", state: "OPEN", draft: true),
        stackPull(104, head: "feat/d", base: "feat/top", state: "MERGED"),
        stackPull(105, head: "feat/e", base: "feat/top", state: "CLOSED"),
      ])
    ]

    let found = parsed(data, [Self.reads[1]])

    #expect(
      found[Self.reads[1]] == [
        expectedNode(103, head: "feat/c", base: "feat/top", state: .open, draft: true),
        expectedNode(104, head: "feat/d", base: "feat/top", state: .merged),
        expectedNode(105, head: "feat/e", base: "feat/top", state: .closed),
      ])
  }

  /// The query reads no repository name, so each node's repo is the repo that its read asked.
  @Test func eachNodesRepoIsItsReadsRepo() {
    let data: JSON = ["q2": connection([stackPull(7, head: "fix/thing", base: "main", owner: "other-owner")])]

    let found = parsed(data)

    #expect(found[Self.reads[2]]?.map(\.repo) == ["other-owner/gadget-repo"])
  }

  @Test func eachReadReadsItsOwnAlias() {
    let data: JSON = [
      "q0": connection([stackPull(101, head: "feat/base", base: "main")]),
      "q1": connection([
        stackPull(103, head: "feat/c", base: "feat/top"), stackPull(104, head: "feat/d", base: "feat/top"),
      ]),
      "q2": connection([]),
    ]

    let found = parsed(data)

    #expect(found[Self.reads[0]]?.map(\.number) == [101])
    #expect(found[Self.reads[1]]?.map(\.number) == [103, 104])
    #expect(found[Self.reads[2]] == [])
  }

  /// `PRStack.build` drops a fork PR as a parent, so the parser keeps every node with the owner it read.
  @Test(arguments: [("someone-else", "someone-else"), ("ACME", "ACME"), (nil, nil)] as [(String?, String?)])
  func parserKeepsEveryNodeWithItsHeadOwner(_ login: String?, _ owner: String?) {
    let data: JSON = ["q0": connection([stackPull(101, head: "feat/base", base: "main", owner: login)])]

    let found = parsed(data, [Self.reads[0]])

    #expect(found[Self.reads[0]]?.count == 1)
    #expect(found[Self.reads[0]]?.first?.headOwner == owner)
  }

  /// `PRStack.build` compares the creation times as text, so the parser passes GitHub's string through.
  @Test func createdAtPassesThroughUnchanged() {
    let data: JSON = [
      "q0": connection([stackPull(101, head: "feat/base", base: "main", createdAt: "2026-11-30T12:34:56Z")])
    ]

    let found = parsed(data, [Self.reads[0]])

    #expect(found[Self.reads[0]]?.first?.createdAt == "2026-11-30T12:34:56Z")
  }

  /// The end time is GitHub's mergedAt for a merged PR and its closedAt for a closed one. GitHub sets closedAt on a
  /// merged PR too.
  @Test(
    arguments: [
      ("MERGED", "2026-11-02T00:00:00Z", "2026-11-02T00:00:00Z", "2026-11-02T00:00:00Z"),
      ("MERGED", "2026-11-02T00:00:00Z", nil, "2026-11-02T00:00:00Z"),
      ("CLOSED", nil, "2026-11-03T00:00:00Z", "2026-11-03T00:00:00Z"),
      ("OPEN", nil, nil, nil),
    ] as [(String, String?, String?, String?)])
  func endedAtIsTheTimeThePRMergedOrClosed(_ state: String, _ mergedAt: String?, _ closedAt: String?, _ ended: String?)
  {
    let data: JSON = [
      "q0": connection([
        stackPull(101, head: "feat/base", base: "main", state: state, mergedAt: mergedAt, closedAt: closedAt)
      ])
    ]

    let found = parsed(data, [Self.reads[0]])

    #expect(found[Self.reads[0]]?.count == 1)
    #expect(found[Self.reads[0]]?.first?.endedAt == ended)
  }

  @Test func nullNodesAreSkipped() {
    let data: JSON = ["q0": ["pullRequests": ["nodes": [.null, stackPull(101, head: "feat/base", base: "main")]]]]

    let found = parsed(data, [Self.reads[0]])

    #expect(found[Self.reads[0]]?.map(\.number) == [101])
  }

  /// A read that GitHub answered gives its nodes, even none. A read whose alias failed is left out, so the next
  /// poll asks again.
  @Test func aliasThatFailedIsLeftOut() {
    let response: JSON = [
      "data": [
        "q0": .null,
        "q1": connection([stackPull(103, head: "feat/c", base: "feat/top")]),
        "q2": connection([]),
      ],
      "errors": [["type": "INTERNAL", "path": ["q0"]]],
    ]

    let found = GitHub.parseStack(response, Self.reads)

    #expect(found[Self.reads[0]] == nil)
    #expect(found[Self.reads[1]]?.map(\.number) == [103])
    #expect(found[Self.reads[2]] == [])
  }

  /// A repo that GitHub reports NOT_FOUND has no PRs, so the walk ends there instead of asking at every poll.
  @Test func repoThatIsNotFoundHasNoPRs() {
    let response: JSON = ["data": ["q0": .null], "errors": [["type": "NOT_FOUND", "path": ["q0"]]]]

    let found = GitHub.parseStack(response, [Self.reads[0]])

    #expect(found[Self.reads[0]] == [])
  }

  @Test func aliasWithAnErrorBelowItIsLeftOut() {
    let response: JSON = [
      "data": ["q0": connection([stackPull(101, head: "feat/base", base: "main")])],
      "errors": [["type": "SERVICE_UNAVAILABLE", "path": ["q0", "pullRequests"]]],
    ]

    let found = GitHub.parseStack(response, [Self.reads[0]])

    #expect(found[Self.reads[0]] == nil)
  }
}
