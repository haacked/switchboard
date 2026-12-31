import Foundation
import SwitchboardCore

/// The open issues that the Issues tab and `sb issues` list, as work items. It keeps nothing itself: it reads sbd's
/// issue cache and settings on the state queue.
final class IssuesSource: WorkItemSource, @unchecked Sendable {
  static let noBacklogView = "no-backlog"
  static let dismiss = "dismiss"
  static let followUp = "follow-up"

  private unowned let service: Service

  init(service: Service) { self.service = service }

  var id: String { Issues.sourceId }

  /// `HostScope` refuses `issues` to a host, and this source answers the same issues.
  var hostsMayRead: Bool { false }

  var descriptor: SourceDescriptor {
    let list = service.queue.sync { service.issueList() }
    // `all` comes first, so the default view lists what `sb issues` lists.
    var views = [IssueScope.all, .team, .mine].map { SourceDescriptor.View(id: $0.rawValue, title: $0.title) }
    if !list.team.backlog.isEmpty { views.append(.init(id: Self.noBacklogView, title: "Without Backlog")) }
    return SourceDescriptor(
      id: id, title: Issues.sourceTitle, symbol: Issues.sourceSymbol, kind: .builtIn, views: views,
      actions: [
        .init(id: Self.dismiss, title: "Not Mine"), .init(id: Self.followUp, title: "Make a Follow-up Instead"),
      ],
      state: Self.state(list), count: list.count(shows: { _ in true }))
  }

  func list(view: String) -> WorkItemList {
    let list = service.queue.sync { service.issueList() }
    return WorkItemList(
      source: id, view: view, items: Self.rows(list, view: view).map(item), polledAt: list.polledAt,
      error: Self.error(list))
  }

  func refresh(olderThan ms: Int64) { service.refreshIssues(olderThan: ms) }

  func detail(id: String) throws -> WorkItemDetail {
    let row = try service.queue.sync {
      let inbox = service.issueCache.inbox(team: service.issueSettings.team)
      // Without marks and dismissals the inbox lists every issue, so a hidden one also has a detail.
      return inbox.list([try cachedIssue(id)], sessions: service.summaries())[0]
    }
    let item = item(row)
    var fields: [WorkItemDetail.Field] = []
    if let author = row.issue.author { fields.append(.init(label: "Author", value: "@\(author)")) }
    // An assignee is no `holder`, because a holder blocks Start.
    if !item.caption.isEmpty { fields.append(.init(label: "Assignees", value: item.caption.joined(separator: ", "))) }
    return WorkItemDetail(item: item, fields: fields, body: row.issue.body)
  }

  func perform(action: String, id: String) throws -> JSON {
    switch action {
    case Self.dismiss:
      try service.queue.sync { service.dismissIssue(try cachedIssue(id)) }
      return ["action": .string(action), "id": .string(id)]
    case Self.followUp:
      let (issue, trusted) = try service.queue.sync {
        let issue = try cachedIssue(id)
        return (issue, service.trustsIssue(issue))
      }
      guard issue.host == nil else { throw APIError(Issues.gitlabStartRefusal) }
      let args = issue.followupArgs(branchPrefix: service.config.branchPrefix, trusted: trusted)
      return try JSON(encoding: service.addFollowup(.object(args)))
    default:
      throw APIError("\(self.id) has no action \(action)")
    }
  }

  func sessions(_ summaries: () -> [SessionSummary]) -> [String: String] {
    let workers = IssueInbox.workers(summaries())
    return service.issueCache.issues.reduce(into: [:]) { found, issue in found[issue.ref] = workers[issue.id] }
  }

  func start(id: String, preset: IssuePreset, group: String?, on target: StartTarget) throws -> ItemStart? {
    guard case .mac(let path) = target else {
      throw APIError("sbd starts an issue's session only on this Mac")
    }
    let issue = try service.queue.sync { try cachedIssue(id) }
    return ItemStart(started: try service.startIssue(issue, preset: preset, group: group, path: path))
  }

  /// The cached issue whose ref is exactly `id`. `Service.cachedIssue` also takes URLs and ignores case, and two
  /// spellings of one issue would then take two start slots. It runs on the state queue.
  private func cachedIssue(_ id: String) throws -> InboxIssue {
    guard let issue = service.issueCache.issues.first(where: { $0.ref == id }) else {
      throw APIError("no item \(id) in \(self.id)")
    }
    return issue
  }

  // MARK: The mapping

  /// The view's rows by bucket, then the backlog, each with the newest update first, as `sb issues` prints them.
  private static func rows(_ list: IssueList, view: String) -> [ListedIssue] {
    let buckets = (IssueScope(rawValue: view) ?? .all).buckets
    let shown = IssueSort.updated.sorted(list.issues.filter { buckets.contains($0.bucket) })
    let rows = buckets.flatMap { bucket in shown.filter { $0.bucket == bucket && !$0.backlog } }
    return view == noBacklogView ? rows : rows + shown.filter(\.backlog)
  }

  private func item(_ row: ListedIssue) -> WorkItem {
    let issue = row.issue
    return WorkItem(
      source: id, id: issue.ref, title: issue.title, url: issue.url, caption: issue.assignees.map { "@\($0)" },
      badges: issue.labels.map { WorkItem.Badge(text: $0) },
      section: row.backlog ? IssueInbox.backlogTitle : row.bucket.title,
      // A GitLab path can read as a GitHub repository, whose checkout is another project's.
      repo: issue.host == nil ? issue.repo : nil, createdAt: issue.createdAt, updatedAt: issue.updatedAt)
  }

  private static func state(_ list: IssueList) -> SourceDescriptor.State {
    if list.sources.isEmpty { return .needsSettings }
    guard list.polledAt == nil, let error = error(list) else { return .ready }
    return .failed(error)
  }

  /// The rate limit or the poll's error, then each source's error, in one text.
  private static func error(_ list: IssueList) -> String? {
    [list.rateLimitText ?? list.error, list.sourceErrorText].compactMap { $0 }.nonEmptyJoined
  }
}
