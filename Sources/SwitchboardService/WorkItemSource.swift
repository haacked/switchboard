import Foundation
import SwitchboardCore

/// Something that tells its tracker about the sessions that work on its items. `ItemLinks` calls it, saves a record of
/// each link, and retries from that record. It calls every method off the state queue.
protocol ItemLinkSource: AnyObject, Sendable {
  /// Runs the step in the tracker. The link is sbd's record as the pass read it. An error means that sbd doesn't know
  /// what the tracker did, except for `LinkRefused`.
  func linkStep(_ step: LinkStep, _ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome
}

/// Something that lists work items and says how a session on one starts. sbd calls every method off the state queue
/// and from several threads at once. `Service+Items` cleans and cuts what a source returns, so a source passes on its
/// tracker's text as it is.
protocol WorkItemSource: ItemLinkSource {
  var descriptor: SourceDescriptor { get }
  /// Every item of the view from the cache. It never waits on the tracker. The view is one of the descriptor's.
  func list(view: String) -> WorkItemList
  /// Reads the tracker into the cache, unless the last read is younger than `ms`. The read can change the
  /// descriptor's views and actions.
  func refresh(olderThan ms: Int64)
  func detail(id: String) throws -> WorkItemDetail
  /// Where a session on the item starts. A source gives at most a template of the session's prompt. `Service+Items`
  /// expands it, because it has to fence the item.
  func startPlan(_ item: WorkItem, branchPrefix: String) -> StartPlan
  /// Runs one of the descriptor's actions on the item, and returns the tracker's answer.
  func perform(action: String, id: String) throws -> JSON
}

/// Whether a read that ended at `polledAt` is less than `ms` old. A time in the future means that the clock went back,
/// so the read's age is unknown.
func isFresh(_ polledAt: Int64?, within ms: Int64, now: Int64) -> Bool {
  polledAt.map { (0..<ms).contains(now - $0) } ?? false
}

/// Where a session on an item works, and what it is called.
struct StartPlan: Equatable {
  /// `owner/name`, or nil when the request has to name the folder.
  var repo: String?
  var branch: String
  var name: String
  /// The source's own prompt, which a start that names no preset uses.
  var preset: IssuePreset?
  /// The values of the placeholders that only this source has, such as `setting.team`. The user wrote them.
  var promptValues: [String: String] = [:]
}

enum LinkStep: Equatable {
  /// `takeover` is the holder that the user takes the item from.
  case start(takeover: WorkItemHolder?)
  /// Finds out what a start did whose end sbd didn't see. `.done` means that sbd's start holds the item.
  case reconcile
  case pullRequest(url: String)
  case end
}

enum LinkOutcome: Equatable {
  /// `token` is the tracker's id of the link, which a start and a reconcile answer.
  case done(token: String? = nil)
  case heldBy(WorkItemHolder)
  /// The link holds nothing in the tracker, so sbd drops its record and sends nothing more.
  case gone
}

/// The start changed nothing in the tracker and can't change anything later. A start whose result is unknown never
/// throws it.
struct LinkRefused: Error {
  var underlying: any Error
}

/// What the steps of one pass share. A pass reads the source's key at most once, and each later call gets the first
/// read's key or error.
final class LinkPass {
  private var first: Result<String, any Error>?

  func key(_ read: () throws -> String) throws -> String {
    let key = first ?? Result { try read() }
    first = key
    return try key.get()
  }
}

extension WorkItemSource {
  func startPlan(_ item: WorkItem, branchPrefix: String) -> StartPlan {
    StartPlan(
      repo: item.repo, branch: WorkItems.branch(for: item, prefix: branchPrefix), name: WorkItems.sessionName(for: item)
    )
  }

  func linkStep(_ step: LinkStep, _ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome { .done() }
}
