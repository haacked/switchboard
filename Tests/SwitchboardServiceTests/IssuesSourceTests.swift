import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// sbd keys an issue by its lowercase id, and an item's id keeps the capitals.
private let ledger = "Acme/Ledger"
private let itemId = "Acme/Ledger#12"
private let gitlabId = "https://gitlab.com/acme/ledger/-/issues/7"
private let mini = RequestOrigin.remote(.host("mini"))

private func issue(
  _ number: Int = 12, in repo: String = ledger, labels: [String] = [], assignees: [String] = [],
  author: String? = "robin-k", host: String? = nil
) -> InboxIssue {
  InboxIssue(
    repo: repo, number: number, title: "Invoice PDF currency",
    url: Issues.url(repo: repo, number: number, host: host) ?? "", body: "Totals show USD.", labels: labels,
    assignees: assignees, author: author, createdAt: "2026-11-01T10:00:00Z", updatedAt: "2026-11-10T10:00:00Z",
    sources: [repo.lowercased()], host: host)
}

private let gitlabIssue = issue(7, in: "acme/ledger", host: "gitlab.com")

/// A service with the sources `issues` and `fixture`, robin-k as the viewer, and ana-m on the team. No folder holds a
/// checkout, so a start that passes every check fails with `Followup.missingCheckout`.
private func withIssues(
  _ issues: [InboxIssue] = [issue()], sources: [IssueSource] = [IssueSource(name: ledger)], backlog: [String] = [],
  _ body: (Service) throws -> Void
) throws {
  let team = IssueTeam(people: ["ana-m"], backlog: backlog)
  let config: [String: JSON] = [
    "repoRoots": ["/nonexistent/repos"], "branchPrefix": "robin/",
    "issues": ["sources": try JSON(encoding: sources), "team": try JSON(encoding: team)],
  ]
  try withItemsService(
    hosts: ["mini": ["kind": "ssh", "destination": .string(LinkBench.destination)]], config: config,
    prepare: { service in
      service.itemSources = [
        Issues.sourceId: IssuesSource(service: service), "fixture": FixtureSource(path: "/nonexistent/items.json"),
      ]
      service.issueCache = IssueCache(viewer: "robin-k")
      service.issueCache.issues = issues
      service.issueCache.polledAt = 5
    }, body)
}

private func ask(
  _ service: Service, _ op: String, _ args: [String: JSON] = [:], from origin: RequestOrigin = .mac
) -> Response {
  let caller = origin == .mac ? testProcessAsApp : .client(pid: nil)
  return service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: origin, caller: caller)
}

/// The answer to a request about an item of Issues. Only `items-do` reads the action.
private func ask(_ service: Service, _ op: String, item id: String, action: String = "dismiss") -> Response {
  ask(service, op, ["source": "issues", "id": .string(id), "action": .string(action)])
}

private func result<T: Decodable>(_ response: Response, as type: T.Type) throws -> T {
  try JSONCoding.convert(try #require(response.result, "\(response.error ?? "")"), to: type)
}

private func descriptor(_ service: Service) throws -> SourceDescriptor {
  let sources = try result(ask(service, "items-sources"), as: [SourceDescriptor].self)
  return try #require(sources.first { $0.id == Issues.sourceId })
}

private func list(_ service: Service) throws -> WorkItemList {
  try result(ask(service, "items", ["source": "issues"]), as: WorkItemList.self)
}

private func detail(_ service: Service, _ id: String) throws -> WorkItemDetail {
  try result(ask(service, "item", item: id), as: WorkItemDetail.self)
}

private func expectStartReachesCheckout(_ service: Service, sourceLocation: SourceLocation = #_sourceLocation) {
  let start = ask(service, "items-start", item: itemId)
  #expect(
    start.error?.contains(Followup.missingCheckout) == true, "\(start.error ?? start.result?.text ?? "")",
    sourceLocation: sourceLocation)
}

private func sessions(_ service: Service) -> [Session] { service.queue.sync { service.entries.values.map(\.session) } }

/// A session with a folder, so its summary has issues. The checkout of the folder is of `repository`.
struct IssueWorker: Sendable {
  var session: Session
  var repository: String?
  var pr: PullRequest?

  init(repository: String? = nil, closes: IssueRef? = nil, _ change: (inout Session) -> Void = { _ in }) {
    session = Session(id: "wkey7", name: "worker", cwd: "/srv/worker", claudeSessionId: "u-wkey7", created: 5)
    session.started = true
    change(&session)
    self.repository = repository
    if let closes {
      pr = PullRequest(
        id: "PR_9", number: 9, url: "https://github.com/acme/books/pull/9", repo: "acme/books", title: "Fix it")
      pr?.closesIssues = [closes]
    }
  }

  /// Adds the session with its checkout read. sbd otherwise starts a lookup of the folder.
  func add(to service: Service) {
    service.queue.sync {
      var entry = Service.Entry(session: session)
      entry.facts.pr = pr
      service.entries[session.id] = entry
      let folder = SitePath(session.cwd, at: service.mac)
      service.checkouts[folder] = (session.cwd, nowMs(), false)
      service.repositories[folder] = Service.CheckoutOrigin(
        github: repository, gitlab: nil, readMs: nowMs(), failed: false)
    }
  }
}

private let ledger12 = IssueRef(repo: "acme/ledger", number: 12)

@Suite struct IssuesSourceTests {
  // MARK: Hosts

  @Test func aHostGetsTheAnswerOfAnUnknownSource() throws {
    try withIssues { service in
      #expect(
        try result(ask(service, "items-sources"), as: [SourceDescriptor].self).map(\.id) == ["fixture", "issues"])
      let hostsSources = ask(service, "items-sources", from: mini)
      #expect(try result(hostsSources, as: [SourceDescriptor].self).map(\.id) == ["fixture"])

      for (op, args) in [("items", ["view": "all"]), ("item", ["id": .string(itemId)])] as [(String, [String: JSON])] {
        let named = { (source: String) in args.merging(["source": .string(source)]) { $1 } }
        let unknown = try #require(ask(service, op, named("nope"), from: mini).error)
        let hidden = ask(service, op, named("issues"), from: mini)

        #expect(hidden.error == unknown.replacingOccurrences(of: "nope", with: "issues"), "\(op)")
        #expect(ask(service, op, named("issues")).ok, "\(op)")
      }
    }
  }

  // MARK: The descriptor

  @Test(
    arguments: [([], ["all", "team", "mine"]), (["icebox"], ["all", "team", "mine", "no-backlog"])]
      as [([String], [String])])
  func theViewWithoutBacklogNeedsABacklogLabel(_ backlog: [String], _ views: [String]) throws {
    try withIssues(backlog: backlog) { service throws in
      #expect(try descriptor(service).views.map(\.id) == views)
    }
  }

  @Test(
    arguments: [
      Named("no sources", (false, "HTTP 500", nil, .needsSettings)),
      Named("an error before any poll", (true, "HTTP 500", nil, .failed("HTTP 500"))),
      Named("an error after a poll", (true, "HTTP 500", 5, .ready)), Named("no poll yet", (true, nil, nil, .ready)),
    ] as [Named<(Bool, String?, Int64?, SourceDescriptor.State)>])
  func theStateFollowsTheSourcesAndThePolls(_ c: Named<(Bool, String?, Int64?, SourceDescriptor.State)>) throws {
    let (hasSource, error, polledAt, state) = c.value
    try withIssues(sources: hasSource ? [IssueSource(name: ledger)] : []) { service throws in
      service.queue.sync {
        service.issueCache.error = error
        service.issueCache.polledAt = polledAt
      }

      #expect(try descriptor(service).state == state)
    }
  }

  // MARK: The error

  /// The rate limit replaces the poll's error until its next try, as in the Issues tab.
  @Test(arguments: [true, false])
  func theErrorHoldsTheRateLimitOrThePollsErrorAndEachSourcesError(_ paused: Bool) throws {
    try withIssues { service in
      service.queue.sync {
        service.issueCache.error = "HTTP 500"
        service.issueCache.pausedUntil = paused ? nowMs() + 3_600_000 : 1
        service.issueCache.sourceErrors = ["acme/web": "was renamed", "acme/books": "is gone"]
      }

      let error = try #require(try list(service).error)

      #expect(error.contains("rate limit") == paused, "\(error)")
      #expect(error.contains("HTTP 500") == !paused, "\(error)")
      let books = try #require(error.range(of: "acme/books: is gone"), "\(error)")
      let web = try #require(error.range(of: "acme/web: was renamed"), "\(error)")
      #expect(books.upperBound < web.lowerBound, "\(error)")
    }
  }

  // MARK: Items

  @Test func anItemHoldsTheIssuesFacts() throws {
    try withIssues([issue(labels: ["P1", "bug"], assignees: ["zed-q", "ana-m"])]) { service in
      let shown = try detail(service, itemId)

      #expect(shown.item.title == "Invoice PDF currency")
      #expect(shown.item.url == "https://github.com/Acme/Ledger/issues/12")
      #expect(shown.item.badges == [WorkItem.Badge(text: "P1"), WorkItem.Badge(text: "bug")])
      #expect(shown.item.createdAt == "2026-11-01T10:00:00Z")
      #expect(shown.item.updatedAt == "2026-11-10T10:00:00Z")
      #expect(
        shown.fields == [
          WorkItemDetail.Field(label: "Author", value: "@robin-k"),
          WorkItemDetail.Field(label: "Assignees", value: "@zed-q, @ana-m"),
        ])
      #expect(shown.body == "Totals show USD.")
      #expect(try list(service).items == [shown.item])
    }
  }

  /// A holder would block Start, so the start reaches the checkout.
  @Test func assigneesHoldNothing() throws {
    try withIssues([issue(assignees: ["zed-q", "ana-m"])]) { service in
      let shown = try detail(service, itemId)

      #expect(shown.holder == nil)
      #expect(shown.item.caption == ["@zed-q", "@ana-m"])
      expectStartReachesCheckout(service)
    }
  }

  /// A second spelling of one issue would take its own start slot and miss the session on the issue. The control is
  /// the exact id in `assigneesHoldNothing` and `dismissHidesTheIssueAndSavesTheCache`.
  @Test(
    arguments: ["item", "items-do", "items-start"],
    ["acme/ledger#12", "https://github.com/Acme/Ledger/issues/12", "Acme/Ledger#99", "#12"])
  func anIdThatNoIssueHasExactlyIsRefused(_ op: String, _ id: String) throws {
    try withIssues { service in
      let answer = ask(service, op, item: id)

      let error = try #require(answer.error, "\(answer.result?.text ?? "")")
      #expect(error.contains(id), "\(error)")
      #expect(!error.contains(Followup.missingCheckout), "\(error)")
      #expect(service.queue.sync { service.issueCache.dismissed }.isEmpty)
      #expect(sessions(service).isEmpty)
    }
  }

  /// `acme/ledger` is a valid GitHub name too, so a repo on the item would point at another project's checkout.
  @Test func aGitLabIssueHasNoRepoAndStartsNothing() throws {
    try withIssues([gitlabIssue], sources: [IssueSource(name: "acme/ledger", host: "gitlab.com")]) { service in
      let row = try #require(try list(service).items.first)
      #expect(row.id == gitlabId)
      #expect(row.repo == nil)
      #expect(try detail(service, gitlabId).item.repo == nil)

      #expect(ask(service, "items-start", item: gitlabId).error == Issues.gitlabStartRefusal)
      #expect(ask(service, "items-do", item: gitlabId, action: "follow-up").error == Issues.gitlabStartRefusal)
      #expect(sessions(service).isEmpty)
    }
  }

  // MARK: Actions

  @Test func dismissHidesTheIssueAndSavesTheCache() throws {
    try withIssues([issue(), issue(13)]) { service in
      let answer = ask(service, "items-do", item: itemId)

      #expect(answer.result == ["action": "dismiss", "id": .string(itemId)], "\(answer.error ?? "")")
      #expect(try list(service).items.map(\.id) == ["Acme/Ledger#13"])
      let saved = try JSONCoding.decode(
        IssueCache.self, from: try String(contentsOfFile: service.home.issues, encoding: .utf8))
      #expect(saved.dismissed == [issue().id: issue().updatedAt])
      #expect(try detail(service, itemId).item.id == itemId)
      expectStartReachesCheckout(service)
    }
  }

  @Test(arguments: [("robin-k", false), ("Ana-M", false), ("zed-q", true), (nil, true)] as [(String?, Bool)])
  func followUpMakesOneFollowUpOfTheUsers(_ author: String?, _ manual: Bool) throws {
    try withIssues([issue(author: author)]) { service in
      let answer = ask(service, "items-do", item: itemId, action: "follow-up")

      let made = sessions(service)
      #expect(made.count == 1, "\(answer.error ?? "")")
      let session = try #require(made.first)
      let followup = try #require(session.followup)
      #expect(answer.result?["id"]?.string == session.id)
      #expect(followup.by == nil && followup.from == nil)
      #expect(followup.repository == ledger)
      #expect(session.branch == "robin/12-invoice-pdf-currency")
      #expect((session.manualMode == true) == manual)
    }
  }

  // MARK: Sessions

  /// The tab, both reads, and the start's check agree on whether a session works on the issue.
  @Test(
    arguments: [
      Named("set with sb issue", (IssueWorker { $0.issue = ledger12 }, true)),
      Named("named by the PR's body", (IssueWorker(closes: ledger12), true)),
      Named("named by the branch", (IssueWorker(repository: "acme/ledger") { $0.branch = "robin/12-dark-mode" }, true)),
      Named(
        "the same number in another repository",
        (IssueWorker(repository: "acme/books") { $0.branch = "robin/12-dark-mode" }, false)),
      Named(
        "a follow-up that waits",
        (
          IssueWorker {
            $0.issue = ledger12
            $0.followup = Followup(prompt: "Fix it")
          }, false
        )),
      Named(
        "a follow-up that started",
        (
          IssueWorker {
            $0.issue = ledger12
            $0.followup = Followup(prompt: "Fix it")
            $0.followup?.started = 6
          }, true
        )),
      Named(
        "a paused session",
        (
          IssueWorker {
            $0.issue = ledger12
            $0.pause = Pause(by: .you, since: 6)
          }, true
        )),
      Named(
        "a done session",
        (
          IssueWorker {
            $0.issue = ledger12
            $0.done = true
          }, true
        )),
      Named("a session on no issue", (IssueWorker(repository: "acme/ledger"), false)),
    ] as [Named<(IssueWorker, Bool)>])
  func aSessionWorksOnAnItemWhenTheTabSaysSo(_ c: Named<(IssueWorker, Bool)>) throws {
    let (worker, works) = c.value
    let expected = works ? worker.session.id : nil
    try withIssues { service in
      worker.add(to: service)

      let row = try #require(service.queue.sync { service.issueList() }.issues.first)
      #expect(row.session == expected)
      #expect((row.bucket == .workedOn) == works)
      #expect(try list(service).items.map(\.session) == [expected])
      #expect(try detail(service, itemId).item.session == expected)
      let error = try #require(ask(service, "items-start", item: itemId).error)
      #expect(error.contains(worker.session.id) == works, "\(error)")
      #expect(error.contains(Followup.missingCheckout) == !works, "\(error)")
    }
  }
}
