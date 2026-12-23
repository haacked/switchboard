import Foundation
import SwitchboardCore

/// Something that lists work items and says how a session on one starts. sbd calls every method but `sessions` off the
/// state queue, and from several threads at once. `Service+Items` cleans and cuts what a source returns, so a source
/// passes on its tracker's text as it is.
protocol WorkItemSource: AnyObject, Sendable {
  /// The descriptor's id. It never changes, and reading it waits on nothing.
  var id: String { get }
  var descriptor: SourceDescriptor { get }
  /// Whether a session on a remote host may read the source. A host that may not gets the answer for an unknown source.
  var hostsMayRead: Bool { get }
  /// Every item of the view from the cache. It never waits on the tracker. The view is one of the descriptor's.
  func list(view: String) -> WorkItemList
  /// Reads the tracker into the cache, unless the last read is younger than `ms`. The read can change the
  /// descriptor's views and actions.
  func refresh(olderThan ms: Int64)
  func detail(id: String) throws -> WorkItemDetail
  /// The sessions that work on the source's items without a `Session.item`, by the item's id. sbd calls it on the state
  /// queue, so it must not take the queue. `summaries` builds a summary of each session that the request may read.
  func sessions(_ summaries: () -> [SessionSummary]) -> [String: String]
  /// Starts a session on the item in the source's own way, or returns nil for sbd's own start. sbd's start uses
  /// `startPlan` and manual mode. A source with its own start checks the item's holder, chooses the session's mode, and
  /// writes its prompt, which has to fence the item's text. It throws for an item that it can't start.
  func start(id: String, preset: IssuePreset, group: String?, path: String?) throws -> ItemStart?
  /// Where sbd's own start puts a session on the item. A source gives at most a template of that session's prompt.
  /// `Service+Items` expands it, because it has to fence the item.
  func startPlan(_ item: WorkItem, branchPrefix: String) -> StartPlan
  /// Runs one of the descriptor's actions on the item, and returns the tracker's answer.
  func perform(action: String, id: String) throws -> JSON
  /// Tells the tracker about a step of a session that works on the item. sbd calls it for no step yet: a step that a
  /// crash interrupts needs a saved record to retry from, and sbd saves none.
  func linkStep(_ step: LinkStep, _ item: WorkItemRef) throws -> LinkOutcome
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
  case start
  case pullRequest(url: String)
  case end(pr: String?, merged: Bool)
}

enum LinkOutcome: Equatable {
  case done
  case heldBy(WorkItemHolder)
  /// The tracker no longer has the item.
  case gone
}

extension WorkItemSource {
  var hostsMayRead: Bool { true }

  func sessions(_ summaries: () -> [SessionSummary]) -> [String: String] { [:] }

  func start(id: String, preset: IssuePreset, group: String?, path: String?) throws -> ItemStart? { nil }

  func startPlan(_ item: WorkItem, branchPrefix: String) -> StartPlan {
    StartPlan(
      repo: item.repo, branch: WorkItems.branch(for: item, prefix: branchPrefix), name: WorkItems.sessionName(for: item)
    )
  }

  func linkStep(_ step: LinkStep, _ item: WorkItemRef) throws -> LinkOutcome { .done }
}
