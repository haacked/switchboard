import Foundation
import SwitchboardCore

/// Something that tells its tracker about the sessions that work on its items. `ItemLinks` calls it, saves a record of
/// each link, and retries from that record. It calls every method off the state queue.
protocol ItemLinkSource: AnyObject, Sendable {
  /// How far the link is with the step's calls, or nil for a step that saves no progress.
  func progress(of step: LinkStep, _ link: ItemLink) -> ItemLink.Progress?
  /// Runs the step in the tracker, or only the next call of a step that has `progress`. The link is sbd's record as
  /// the pass read it. Without progress, an error means that sbd doesn't know what the tracker did, except for
  /// `LinkRefused`. With progress, only `LinkUnknown` means that.
  func linkStep(_ step: LinkStep, _ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome
  /// How the item reads after a start call that worked, or nil when sbd doesn't know or never compares it.
  func markAfterStart(_ link: ItemLink, _ pass: LinkPass) -> String?
  /// Reads the source's list again without waiting, because sbd changed an item.
  func refreshLater()
  /// Who holds the item whose start this source's tracker refused, or nil when a read doesn't say. The engine asks the
  /// `LinkRefused.holderSource` after it deleted the start's record.
  func holder(afterRefusedStartOf link: ItemLink, _ pass: LinkPass) -> WorkItemHolder?
}

/// Something that lists work items and says how a session on one starts. sbd calls every method but `sessions` off the
/// state queue, and from several threads at once. `Service+Items` cleans and cuts what a source returns, so a source
/// passes on its tracker's text as it is.
protocol WorkItemSource: ItemLinkSource {
  /// The descriptor's id. It never changes, and reading it waits on nothing.
  var id: String { get }
  var descriptor: SourceDescriptor { get }
  /// Whether a session on a remote host may read the source. A host that may not gets the answer for an unknown source.
  var hostsMayRead: Bool { get }
  /// The id as the source lists it, or nil when it can't name one of the source's items. It waits on nothing.
  func itemId(_ id: String) -> String?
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
  /// writes its prompt, which has to fence the item's text. It throws for an item that it can't start,
  /// and for a target that it can't start on.
  func start(id: String, preset: IssuePreset, group: String?, on target: StartTarget) throws -> ItemStart?
  /// Where sbd's own start puts a session on the item. A source gives at most a template of that session's prompt.
  /// `Service+Items` expands it, because it has to fence the item.
  func startPlan(_ item: WorkItem, branchPrefix: String) -> StartPlan
  /// Runs one of the descriptor's actions on the item, and returns the tracker's answer, or a `WorkItemActionResult` for
  /// an action with `hasResult`. sbd has checked the item's state for an action with `needsDetail`.
  func perform(action: String, id: String) throws -> JSON
  /// The record of a start on the item, or nil when the source's tracker hears nothing about sessions. It throws when
  /// the item, or the holder that `takeover` takes it from, lacks a value that a later step needs.
  func newLink(for item: WorkItem, _ plan: StartPlan, takeover: WorkItemHolder?) throws -> ItemLink?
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
  /// The values of the placeholders that only this source has, such as `setting.team`, and its own `item.slug`. They
  /// go into the prompt without a fence, so only the user and the manifest write them, or they hold only letters,
  /// digits, and dashes.
  var promptValues: [String: String] = [:]
  /// What the source says in every first message, whatever preset the start uses. It has the same placeholders.
  var note: String?
}

enum LinkStep: Equatable {
  /// `takeover` is the holder that the user takes the item from.
  case start(takeover: WorkItemHolder?)
  /// Finds out what a start did whose end sbd didn't see. `.done` means that sbd's start holds the item.
  case reconcile
  case pullRequest(url: String)
  case end(ItemLink.End)
}

enum LinkOutcome: Equatable {
  /// `token` is the tracker's id of the link, which a start and a reconcile answer.
  case done(token: String? = nil)
  /// One call worked, and the step isn't over.
  case partly(token: String? = nil)
  case heldBy(WorkItemHolder)
  /// The link holds nothing in the tracker, so sbd drops its record and sends nothing more.
  case gone
  /// The step makes no call, or no further one, and the item stays as it is in the tracker. The text says why.
  case left(String)
}

/// The step changed nothing in the tracker and can't change anything later. For a start, that covers a call that sbd
/// never sent. For every other step, the tracker answered with a refusal. A call whose result is unknown never throws
/// it.
struct LinkRefused: Error, CustomStringConvertible {
  var underlying: any Error
  /// The source whose tracker refused a start over someone else's claim, so its read of the item names the holder. A
  /// source that an update replaced meanwhile refuses that read, which a newer manifest could send to another place.
  var holderSource: (any ItemLinkSource)?
  /// Renews the sign-in that the tracker refused at the claim of a start. It is a call over the network, so the engine
  /// runs it after it deleted the start's record.
  var renewSignIn: (@Sendable () -> Void)?
  var description: String { "\(underlying)" }
}

/// The call may have run.
struct LinkUnknown: Error, CustomStringConvertible {
  var underlying: any Error
  var description: String { "\(underlying)" }
}

/// The extension can't make the link's calls as it is now, such as while it is off. sbd sent nothing, and only a change
/// of the extension helps.
struct LinkBlocked: Error, CustomStringConvertible {
  var why: String
  var description: String { why }
}

/// What the steps of one pass share. A pass reads the source's key at most once, and each later call gets the first
/// read's key or error.
final class LinkPass {
  private var first: Result<String, any Error>?
  private var loaded: AnyObject?

  /// Runs `load` once for a source that keeps its key or error itself. An extension that changes during the pass is
  /// another source, whose key can differ.
  func loadKey(of source: AnyObject, _ load: () -> Void) {
    guard loaded !== source else { return }
    loaded = source
    load()
  }

  func key(_ read: () throws -> String) throws -> String {
    let key = first ?? Result { try read() }
    first = key
    return try key.get()
  }
}

extension ItemLinkSource {
  func progress(of step: LinkStep, _ link: ItemLink) -> ItemLink.Progress? { nil }

  func markAfterStart(_ link: ItemLink, _ pass: LinkPass) -> String? { nil }

  func refreshLater() {}

  func holder(afterRefusedStartOf link: ItemLink, _ pass: LinkPass) -> WorkItemHolder? { nil }
}

extension WorkItemSource {
  func newLink(for item: WorkItem, _ plan: StartPlan, takeover: WorkItemHolder?) throws -> ItemLink? { nil }

  var hostsMayRead: Bool { true }

  func itemId(_ id: String) -> String? { id }

  func sessions(_ summaries: () -> [SessionSummary]) -> [String: String] { [:] }

  func start(id: String, preset: IssuePreset, group: String?, on target: StartTarget) throws -> ItemStart? { nil }

  func startPlan(_ item: WorkItem, branchPrefix: String) -> StartPlan {
    StartPlan(
      repo: item.repo, branch: WorkItems.branch(for: item, prefix: branchPrefix), name: WorkItems.sessionName(for: item)
    )
  }

  func linkStep(_ step: LinkStep, _ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome {
    throw LinkRefused(underlying: APIError("\(id) has no link steps"))
  }
}
