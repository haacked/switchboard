import AppKit
import SwiftTerm
import SwiftUI
import SwitchboardCore
import Testing
import os

@testable import SwitchboardApp

final class Counter: Sendable {
  private let count = OSAllocatedUnfairLock(initialState: 0)
  var value: Int { count.withLock { $0 } }
  @discardableResult func increment() -> Int {
    count.withLock {
      $0 += 1
      return $0
    }
  }
}

struct Boom: Error {}

struct Refusal: Error, CustomStringConvertible {
  var description: String
}

/// A stand-in for a cancellable call to sbd. It records each call's request and token. A held call waits for a release
/// before it answers, and it ignores a cancel, as a call whose cancel lost the race does.
final class CallStub<Request: Sendable>: Sendable {
  private let calls = OSAllocatedUnfairLock<[(request: Request, token: CallCancel)]>(initialState: [])
  private let finished = Counter()
  private let release = DispatchSemaphore(value: 0)
  private let holding: @Sendable (Int) -> Bool
  private let answering: @Sendable (Request) throws -> JSON

  /// `holding` gets the call's number, from 1, and says whether that call waits for a release.
  init(holding: @escaping @Sendable (Int) -> Bool, answering: @escaping @Sendable (Request) throws -> JSON) {
    self.holding = holding
    self.answering = answering
  }

  var requests: [Request] { calls.withLock { $0.map(\.request) } }
  var tokens: [CallCancel] { calls.withLock { $0.map(\.token) } }
  /// How many calls have returned or thrown.
  var returned: Int { finished.value }

  /// Lets one held call answer.
  func releaseOne() { release.signal() }

  /// Lets every held call answer, so no queue thread stays blocked after a test.
  func releaseAll() { for _ in 0..<8 { release.signal() } }

  var call: @Sendable (Request, CallCancel) throws -> JSON {
    { [self] request, token in
      let number = calls.withLock { calls in
        calls.append((request, token))
        return calls.count
      }
      defer { finished.increment() }
      if holding(number) { release.wait() }
      return try answering(request)
    }
  }
}

/// Waits for the main-actor work that `perform` queues after the request ends.
@MainActor func settle(_ done: () -> Bool) async {
  for _ in 0..<300 {
    var finished = false
    let cost = ContinuousClock().measure { finished = done() }
    if finished { return }
    // A check that reads a view's accessibility elements can take 50 ms of the main actor, which all suites share.
    try? await Task.sleep(for: max(.milliseconds(10), cost * 3))
  }
}

/// Runs `body` with the terminal view of the pane that `root` draws in a window.
@MainActor func withHostedPane<T>(_ root: some View, _ body: (PaddedTerminalView) async throws -> T) async throws
  -> T
{
  let host = NSHostingView(rootView: root)
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentView = host
  defer { window.close() }
  host.layoutSubtreeIfNeeded()
  let view = try #require(host.firstDescendant(PaddedTerminalView.self))
  defer {
    view.stopMonitor()
    view.terminal.terminate()
  }
  return try await body(view)
}

// MARK: - Models

/// A client that finds no sbd, so a request fails at once. `Client()` reads
/// `SB_HOME`, which can name the user's running sbd. A refresh from that sbd
/// replaces the test's groups and sessions.
func offlineClient() -> Client {
  Client(home: Home(path: NSTemporaryDirectory() + "no-sbd-" + UUID().uuidString))
}

/// The width that `view` takes when nothing squeezes it.
@MainActor func idealWidth<V: View>(_ view: V) -> CGFloat {
  NSHostingView(rootView: view.fixedSize()).fittingSize.width
}

/// The width that `view` takes when its parent offers it `width`.
@MainActor func fittedWidth<V: View>(of view: V, offered width: CGFloat) -> CGFloat {
  fittedSize(of: view, offered: width).width
}

/// The size that `view` takes when its parent offers it `width` and any height.
@MainActor func fittedSize<V: View>(of view: V, offered width: CGFloat) -> CGSize {
  NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
}

/// A model on `offlineClient()`. `apply` sets the Dock badge, which needs NSApp.
@MainActor
func offlineModel() -> BoardModel {
  _ = NSApplication.shared
  return BoardModel(client: offlineClient())
}

/// A model like `offlineModel`, built with an org filter, a group filter, and an optional store for both.
@MainActor
func orgFilterModel(
  _ filter: OrgFilter = OrgFilter(), groupFilter: GroupFilter = GroupFilter(), store: UserDefaults? = nil
) -> BoardModel {
  _ = NSApplication.shared
  return BoardModel(client: offlineClient(), viewSettingsStore: store, orgFilter: filter, groupFilter: groupFilter)
}

let posthogOnly = OrgFilter(keys: ["posthog"])

/// The picks of the item with `ref`: an option with each label, ticked at its number in the order given.
func tickedPicks(_ ticked: KeyValuePairs<Int, String> = [:], ref: String) -> OptionPicks {
  var picks = OptionPicks(ref: ref)
  for (number, label) in ticked { picks.toggle(number, TriageOption(label: label, action: .send)) }
  return picks
}

/// A plan row as `PlanSummary` lists it for a follow-up. `ref` is what sbd resolves the row by.
func followUpRow(_ item: String, number: String? = nil, ref: String) -> PlanRow {
  var row = PlanRow(text: "| \(number ?? "") | \(item) | Not started |", changed: 0, prs: [])
  row.number = number
  row.item = item
  row.ref = ref
  return row
}

extension BoardModel {
  /// The rows of the Chats list and then those of the Sessions list, whichever shows.
  var listedIDs: [String] { order(of: .chats) + order(of: .sessions) }
}

/// A model that has applied `list`.
@MainActor
func appliedModel(_ list: [SessionSummary], followups: [SessionSummary]? = nil) -> BoardModel {
  let model = offlineModel()
  model.apply(.success(list), followups: followups)
  return model
}

/// A model on the drafts of `folder` that has applied `s`, as the app after a launch.
@MainActor
func launched(_ folder: String, _ s: SessionSummary) -> BoardModel {
  _ = NSApplication.shared
  let model = BoardModel(client: offlineClient(), draftsFolder: folder)
  model.apply(.success([s]), followups: nil)
  return model
}

/// Runs `action` on a model whose `send` counts requests, waits until sbd gets
/// the first one, and returns that request and the count at that moment.
@MainActor
func firstRequest(_ action: (BoardModel) -> Void) async -> (op: String, args: [String: JSON], count: Int) {
  let model = offlineModel()
  return await countedFirst(model) { action(model) }
}

/// The first request that sbd gets after `action` runs. A `stop` follows the action, and the model sends requests
/// in order on one queue. A first request of `stop` therefore means that the action sent nothing. The action reads
/// the model's state before the test awaits, because a refresh after sbd answers can replace the groups.
@MainActor
func firstSent(_ model: BoardModel, _ action: () -> Void) async -> (op: String, args: [String: JSON]) {
  let first = await countedFirst(model) {
    action()
    model.stop("end")
  }
  return (first.op, first.args)
}

/// Runs `action` with the model's `send` counting requests, and returns the first request and the count once the
/// test resumes.
@MainActor
private func countedFirst(_ model: BoardModel, _ action: () -> Void) async
  -> (op: String, args: [String: JSON], count: Int)
{
  let sent = Counter()
  let (op, args) = await withCheckedContinuation { first in
    model.send = { op, args in
      if sent.increment() == 1 { first.resume(returning: (op, args)) }
      return .null
    }
    action()
  }
  return (op, args, sent.value)
}

extension SentRequests {
  /// Waits until sbd has got a request of `op`, for at most 3 seconds.
  @MainActor func wait(for op: String) async {
    await settle { self.ops.contains(op) }
  }
}

/// A model whose `send` records every request. sbd refuses a request with the message that `refuse` returns, and
/// answers the rest with null. `perform`'s trailing refresh reads through the client, so it never shows here. The
/// model applies `list` when it is given.
@MainActor
func recordingModel(
  _ list: [SessionSummary]? = nil, refuse: @escaping @Sendable (String, [String: JSON]) -> String? = { _, _ in nil }
) -> (BoardModel, SentRequests) {
  let model = list.map { appliedModel($0) } ?? offlineModel()
  let sent = SentRequests()
  model.send = { op, args in
    sent.append(op, args)
    if let refusal = refuse(op, args) { throw Refusal(description: refusal) }
    return .null
  }
  return (model, sent)
}

@MainActor
final class Field {
  var text: String
  init(_ text: String) { self.text = text }
  var binding: Binding<String> { Binding(get: { self.text }, set: { self.text = $0 }) }
}

/// A model whose requests wait until the test signals the semaphore. The
/// counter counts the requests that reach sbd. The model applies `list` when it is given.
@MainActor
func heldModel(_ list: [SessionSummary]? = nil) -> (BoardModel, DispatchSemaphore, Counter) {
  let model = list.map { appliedModel($0) } ?? offlineModel()
  let release = DispatchSemaphore(value: 0)
  let requests = Counter()
  model.send = { _, _ in
    requests.increment()
    release.wait()
    return .null
  }
  return (model, release, requests)
}

// MARK: - Sessions

/// A session whose triage item is a decision, or a card when `card` is true.
func needsItem(_ id: String, manager: Bool = false, state: AttentionState = .needsYou, card: Bool = false)
  -> SessionSummary
{
  var s = SessionSummary(
    id: id, name: id, cwd: "/tmp", repo: nil, branch: nil, claudeSessionId: id, state: state, reason: "",
    since: 0, lastActivity: 0, live: true, claudePid: nil, attached: false, lastReply: nil, waits: [], notes: [])
  s.triage = TriageItem(title: "Pick one", kind: .decision, summary: "", source: card ? .card : .summary)
  s.manager = manager ? true : nil
  if manager { s.kind = .manager }
  return s
}

/// A row for a docket review of o/r#1. It also has a `pr` for o/r#5, which only a stray `pr` event could give it.
func docketRow(url: String) -> SessionSummary {
  var s = docketSession("a")
  s.docket?.url = url
  s.pr = prWithOwners()
  return s
}

/// PR o/r#5, which waits for its code owners.
func prWithOwners() -> PRSummary {
  var pr = PRSummary(PullRequest(id: "PR_5", number: 5, url: "https://github.com/o/r/pull/5", repo: "o/r"))
  pr.codeOwners = CodeOwnerStatus(satisfied: false, groups: [])
  return pr
}

/// A yes-or-no decision headed "Header N" that asks "Question N?".
func yesNoDecision(_ number: Int) -> PendingDecision {
  PendingDecision(
    number: number, header: "Header \(number)", question: "Question \(number)?",
    options: [PendingDecision.Option(label: "Yes"), PendingDecision.Option(label: "No")])
}

/// A session whose item shows yes-or-no decisions 1 to 3 under `ref`.
func listed(_ id: String, ref: String = "summary:1") -> SessionSummary {
  var s = needsItem(id)
  s.triage?.ref = ref
  s.triage?.decisions = [1, 2, 3].map(yesNoDecision)
  return s
}

/// A session whose triage item comes from a real card of `kind`, as sbd builds it.
func needsItem(_ id: String, manager: Bool = false, state: AttentionState = .needsYou, waitingOn kind: Card.Kind) throws
  -> SessionSummary
{
  try carded(needsItem(id, manager: manager, state: state), kind: kind)
}

/// The chat of group `group`, whose triage item is a decision.
func chatItem(_ id: String, group: String, state: AttentionState = .needsYou) -> SessionSummary {
  var s = needsItem(id, state: state)
  s.chat = group
  s.kind = .chat
  return s
}

/// The operator, with the newest activity of any session. One that needs you has an open prompt, which is what
/// `ChatMark` reads.
func operatorItem(_ id: String = "op", state: AttentionState = .needsYou) -> SessionSummary {
  var s = needsItem(id, manager: true, state: state)
  s.openPrompt = state == .needsYou
  s.kind = .operator
  s.name = Manager.operatorName
  s.lastActivity = 1_000
  return s
}

/// A work session `a`, a group chat `c`, a Manager conversation `m`, and the operator `op`.
var everyKind: [SessionSummary] {
  [needsItem("a"), chatItem("c", group: "g1"), needsItem("m", manager: true), operatorItem()]
}

/// The session in `everyKind` whose id is `id`.
func everyKindSession(_ id: String) throws -> SessionSummary {
  try #require(everyKind.first { $0.id == id })
}

/// The chat of group `group`, which waits on card `card` of `kind`.
func chatCard(
  _ id: String, group: String, kind: Card.Kind = .permission, state: AttentionState = .needsYou, card: Int64 = 1
) throws -> SessionSummary {
  try carded(chatItem(id, group: group, state: state), kind: kind, card: card)
}

/// The session with one card of `kind` and the item that sbd builds from it.
/// A permission or question card's dialog also shows.
func carded(_ s: SessionSummary, kind: Card.Kind, card id: Int64 = 1) throws -> SessionSummary {
  var s = s
  s.cards = [try cardFixture(id, session: s.id, kind: kind)]
  s.openPrompt = kind == .permission || kind == .question
  s.triage = TriageItem(
    title: "Card \(id)", kind: kind == .question ? .question : .approval, summary: "", source: .card, ref: "card:\(id)")
  return s
}

/// A card as sbd lists it. A send card holds a message to group g1. An mcp card asks to add grafana.
func cardFixture(_ id: Int64, session: String, kind: Card.Kind) throws -> Card {
  var json: [String: JSON] = [
    "id": .number(Double(id)), "session": .string(session), "kind": .string(kind.rawValue), "tool": "Bash",
    "summary": "`touch x`", "input": [:], "questions": [], "since": 0, "deferred": false, "hookClosed": false,
  ]
  if kind == .send {
    json["tool"] = "send_group"
    json["send"] = ["group": "g1", "groupName": "Flags", "text": "Rebase.", "targets": [], "expires": 0]
  }
  if kind == .mcp {
    json["tool"] = "request_mcp_server"
    json["summary"] = "add grafana to this conversation"
    json["mcpRequest"] = ["servers": ["grafana"], "reason": "Read the deploy dashboards."]
  }
  return try JSONCoding.convert(JSON.object(json), to: Card.self)
}

/// A work session in its own folder whose remotes sbd has read, or not read when `read` is nil.
func orgSession(
  _ id: String, _ repository: String?, read: Bool? = true, state: AttentionState = .working, group: String? = nil
) -> SessionSummary {
  var s = needsItem(id, state: state)
  s.cwd = "/r/\(id)"
  s.repo = "/r/\(id)"
  s.repository = repository
  s.repositoryRead = read
  s.group = group
  return s
}

/// A work session in group `group`, or in no group when it is nil. Its repository is `<org>/<id>`, or none
/// (Local) when `org` is nil.
func groupedSession(
  _ id: String, group: String?, org: String? = "PostHog", state: AttentionState = .working
) -> SessionSummary {
  orgSession(id, org.map { "\($0)/\(id)" }, state: state, group: group)
}

/// A follow-up that has not started. It shows in the sidebar's Not started section, which starts collapsed.
func unstartedFollowup(_ id: String, _ repository: String? = nil) -> SessionSummary {
  var s = needsItem(id, state: .notStarted)
  s.cwd = ""
  s.followup = Followup(prompt: "p", repository: repository)
  return s
}

/// A docket row, which reviews a PR and runs no claude of its own.
func docketSession(_ id: String) -> SessionSummary {
  var s = needsItem(id)
  s.cwd = ""
  s.docket = DocketSummary(DocketSession(pullRequest: "o/r#1", url: "https://github.com/o/r/pull/1"), DocketStatus())
  return s
}

/// A finished session that holds `notes`, in the worktree of branch haacked/fix.
func notedSession(_ notes: [Note], state: AttentionState = .done, id: String = "s1") -> SessionSummary {
  SessionSummary(
    id: id, name: "fix", cwd: "/worktrees/posthog/haacked/fix", repo: "/repos/posthog", branch: "haacked/fix",
    claudeSessionId: "c", state: state, reason: "", since: 0, lastActivity: 0, live: false, claudePid: nil,
    attached: false, lastReply: nil, waits: [], notes: notes)
}

/// The last reply of a Slack thread's status, as sbd sends it.
struct LastReplyFixture {
  var t: Int64
  var user = "U0OTHER"
  var name: String? = "Alice"
  var you = false
}

/// A Slack link's `status` as sbd sends it in `ls`. The app decodes it from this JSON.
func slackStatusFixture(
  replies: Int? = nil, lastReply: LastReplyFixture? = nil, read: Int64? = nil, error: String? = nil,
  watched: Bool = true, newReply: Bool = false
) throws -> SlackThreadStatus {
  var json: [String: JSON] = ["watched": .bool(watched), "newReply": .bool(newReply)]
  if let replies { json["replies"] = .number(Double(replies)) }
  if let read { json["read"] = .number(Double(read)) }
  if let error { json["error"] = .string(error) }
  if let lastReply {
    var reply: [String: JSON] = [
      "t": .number(Double(lastReply.t)), "user": .string(lastReply.user), "you": .bool(lastReply.you),
    ]
    if let name = lastReply.name { reply["name"] = .string(name) }
    json["lastReply"] = .object(reply)
  }
  return try JSONCoding.convert(JSON.object(json), to: SlackThreadStatus.self)
}

/// An artifact at `https://claude.ai/artifact/<id>`, first published at `published`.
func artifactFixture(
  _ id: String, title: String? = nil, artifactId: String? = nil, published: Int64 = 0, updated: Int64? = nil,
  removed: Int64? = nil
) -> SessionArtifact {
  SessionArtifact(
    url: "https://claude.ai/artifact/\(id)", artifactId: artifactId, title: title ?? id, published: published,
    updated: updated ?? published, removed: removed)
}

// MARK: - Cards

/// A permission card that asks to run `ls` in the session.
func permissionCard(_ id: Int64, session: String, hookClosed: Bool = false) throws -> Card {
  let json: JSON = [
    "id": .number(Double(id)), "session": .string(session), "kind": "permission", "tool": "Bash", "summary": "`ls`",
    "input": [:], "questions": [], "since": 0, "deferred": false, "hookClosed": .bool(hookClosed),
  ]
  return try JSONCoding.convert(json, to: Card.self)
}

// MARK: - Notes and issues

/// A plain note, or a to-do when `kind` is `.todo`. A nil `kind` is a row that an older sbd stored.
func noteFixture(_ id: String, _ text: String, kind: Note.Kind? = .note, resolved: Bool = false, t: Int64 = 0) -> Note {
  var n = Note(id: id, text: text, by: .you, t: t, kind: kind)
  if resolved { n.resolved = Note.Resolution(t: t + 1, by: .you, how: "resolved") }
  return n
}

func todoFixture(_ id: String, _ text: String, resolved: Bool = false) -> Note {
  noteFixture(id, text, kind: .todo, resolved: resolved)
}

func isDelete(_ a: SessionMenuAction) -> Bool {
  if case .delete = a { return true }
  return false
}

/// An issue that the session's PR body links.
func bodyIssue(_ number: Int, _ repo: String = "PostHog/posthog") -> SessionIssue {
  SessionIssue(repo: repo, number: number, via: .body, url: "https://github.com/\(repo)/issues/\(number)")
}

/// An issue that the session's branch name links.
let branchIssue = SessionIssue(repo: nil, number: 123, via: .branch, url: nil)

// MARK: - Keys and colors

extension EventModifiers {
  /// SwiftUI's `.function`, which macOS 12 deprecates. AppKit still sets the
  /// flag on arrow keys. SwiftUI passes it on in a key press's modifiers.
  static let functionKey = EventModifiers(rawValue: 64)
}

enum Mode: String, CaseIterable, CustomTestStringConvertible {
  case light, dark

  var appearance: NSAppearance { NSAppearance(named: self == .light ? .aqua : .darkAqua)! }
  var other: Mode { self == .light ? .dark : .light }
}

struct RGB: Equatable {
  let red: Double
  let green: Double
  let blue: Double

  static let black = RGB(red: 0, green: 0, blue: 0)

  /// WCAG 2 relative luminance.
  var luminance: Double {
    func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
  }

  /// WCAG 2 contrast ratio, from 1 to 21.
  func contrast(with other: RGB) -> Double {
    let (high, low) = (max(luminance, other.luminance), min(luminance, other.luminance))
    return (high + 0.05) / (low + 0.05)
  }

  func isClose(to other: RGB) -> Bool {
    let tolerance = 1.0 / 255
    return abs(red - other.red) <= tolerance && abs(green - other.green) <= tolerance
      && abs(blue - other.blue) <= tolerance
  }
}

extension RGB {
  init(_ color: SwiftTerm.Color) {
    self.init(red: Double(color.red) / 65535, green: Double(color.green) / 65535, blue: Double(color.blue) / 65535)
  }

  /// Converts a color without resolving it under an appearance. A dynamic system color that
  /// `TerminalTheme` left unresolved therefore fails the tests instead of passing.
  init(_ color: NSColor, over backdrop: RGB = .black) {
    let srgb = color.usingColorSpace(.sRGB)!
    let alpha = Double(srgb.alphaComponent)
    // AppKit draws a translucent color over the backdrop. The reader sees the blend.
    self.init(
      red: Double(srgb.redComponent) * alpha + backdrop.red * (1 - alpha),
      green: Double(srgb.greenComponent) * alpha + backdrop.green * (1 - alpha),
      blue: Double(srgb.blueComponent) * alpha + backdrop.blue * (1 - alpha))
  }
}

// MARK: - Self-driving

/// A PostHog user UUID that the Self-driving settings name as a reviewer.
let reviewerTeam = "0d6f1c3e-8a2b-4c5d-9e7f-1a2b3c4d5e6f"

/// The tag that `selfDrivingListFixture` configures. It is not a default tag, so a filter that reads
/// `SelfDrivingSettings().tags` instead of the reply's tags keeps no report.
let flagsTag = "flags-x"

/// A report with the hex id `id`, which `SelfDriving.isReportId` accepts.
func reportFixture(
  _ id: String, priority: String? = "P2", tags: [String] = [flagsTag], createdAt: String? = "2026-11-20T10:00:00Z",
  title: String? = nil, repoSlug: String? = "PostHog/posthog"
) -> InboxReport {
  InboxReport(
    id: id, title: title ?? "Report \(id)", summaryLead: "Lead \(id)", priority: priority, tags: tags,
    repoSlug: repoSlug, isSuggestedReviewer: true, createdAt: createdAt,
    posthogURL: SelfDriving.reportURL(appURL: "https://us.posthog.com", projectId: 2, id: id))
}

/// Why sbd's settings hide the Self-driving view.
enum SelfDrivingHiddenBy: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case disabled, noReviewers, noProject
}

/// The `selfdriving` answer for `reports`, which it sorts as sbd does. It shows the view unless `hiddenBy` names a
/// setting that hides it.
func selfDrivingListFixture(
  _ reports: [InboxReport] = [], hiddenBy: SelfDrivingHiddenBy? = nil, tags: [String] = [flagsTag],
  error: SelfDrivingError? = nil
) -> SelfDrivingList {
  var settings = SelfDrivingSettings()
  settings.enabled = hiddenBy != .disabled
  settings.reviewers = hiddenBy == .noReviewers ? [] : [reviewerTeam]
  settings.projectId = hiddenBy == .noProject ? 0 : 2
  settings.tags = tags
  return SelfDrivingList(
    settings: settings, reports: SelfDriving.sorted(reports), polledAt: 1_000, reading: false, error: error)
}

/// The detail that `inbox-reports-retrieve` gives for `report`, parsed from PostHog's snake-case fields. A nil
/// `workState` leaves the field out.
func reportDetailFixture(_ report: InboxReport, workState: String?, assignee: JSON = .null) throws
  -> InboxReportDetail
{
  var json: [String: JSON] = [
    "id": .string(report.id), "title": .string(report.title), "summary": "## What happened\n\nThe flag broke.",
    "signal_count": 3, "tags": .array(report.tags.map(JSON.string)),
    "priority": report.priority.map(JSON.string) ?? .null,
    "_posthogUrl": .string(report.posthogURL), "assignee": assignee,
  ]
  if let workState { json["work_state"] = .string(workState) }
  return try InboxReportDetail.parse(.object(json), appURL: "https://us.posthog.com", projectId: 2)
}

/// A model that has applied a `selfdriving` answer that shows the view with `reports`.
@MainActor
func selfDrivingModel(
  _ reports: [InboxReport] = [], sessions: [SessionSummary] = [], tags: [String] = [flagsTag],
  store: UserDefaults? = nil
) -> BoardModel {
  let model = orgFilterModel(store: store)
  if !sessions.isEmpty { model.apply(.success(sessions), followups: nil) }
  model.apply(selfDrivingList: selfDrivingListFixture(reports, tags: tags))
  return model
}

/// A work session that `selfdriving-start` started on `report`. `reportId` replaces the report's id in the session's
/// report link.
func reportSessionFixture(_ id: String, on report: InboxReport, reportId: String? = nil) -> SessionSummary {
  var s = needsItem(id)
  s.name = "report-\(report.id.prefix(8))"
  s.selfDrivingReport = SelfDrivingReportRef(reportId: reportId ?? report.id, url: report.posthogURL)
  return s
}

/// sbd as the Self-driving view sees it. It records every request, answers an op with the reply set for it or with
/// null, and refuses an op with the message set for it. With `holdsRun`, a `selfdriving-run` waits until the test
/// signals `runGate`. With `holdsStart`, a `selfdriving-start` waits until the test signals `startGate`. No other
/// op waits.
final class FakeSelfDrivingSbd: Sendable {
  let sent = SentRequests()
  let runGate: DispatchSemaphore?
  let startGate: DispatchSemaphore?
  private let answers = OSAllocatedUnfairLock<(replies: [String: JSON], refusals: [String: String])>(
    initialState: ([:], [:]))

  init(holdsRun: Bool = false, holdsStart: Bool = false) {
    runGate = holdsRun ? DispatchSemaphore(value: 0) : nil
    startGate = holdsStart ? DispatchSemaphore(value: 0) : nil
  }

  func reply(_ op: String, _ value: JSON) {
    answers.withLock {
      $0.refusals[op] = nil
      $0.replies[op] = value
    }
  }

  func refuse(_ op: String, _ message: String) {
    answers.withLock { $0.refusals[op] = message }
  }

  /// The number of `op` requests that reached sbd.
  func count(_ op: String) -> Int { sent.ops.filter { $0 == op }.count }

  var send: @Sendable (String, [String: JSON]) throws -> JSON {
    { [self] op, args in
      sent.append(op, args)
      if op == "selfdriving-run" { runGate?.wait() }
      if op == "selfdriving-start" { startGate?.wait() }
      let (reply, refusal) = answers.withLock { ($0.replies[op], $0.refusals[op]) }
      if let refusal { throw APIError(refusal) }
      return reply ?? .null
    }
  }
}

extension TabDescriptor {
  /// The strip while every built-in view shows.
  static let builtIn = withShortcuts(MainView.allCases.map { TabDescriptor($0) })
}

/// The lookups for `TabDescriptor.builtIn`. The app passes its model's tabs instead.
extension AppShortcut {
  var title: String { title(in: TabDescriptor.builtIn) }
  var menuTitles: [String] { menuTitles(in: TabDescriptor.builtIn) }
  static func entry(menuTitle: String, in tabs: [TabDescriptor] = TabDescriptor.builtIn) -> AppShortcut? {
    entries(menuTitle: menuTitle, in: tabs).first
  }
}

/// Every test builds its nodes here, so a change to Node's initializer changes only this function. A merged or closed
/// node ends after every node's creation time, so it stays the parent of the PRs that build on it.
func stackNode(
  _ number: Int, head: String, base: String, state: PRState = .open, draft: Bool = false, repo: String = "acme/widgets"
) -> PRStack.Node {
  PRStack.Node(
    repo: repo, number: number, title: "PR \(number)", url: "https://github.com/\(repo)/pull/\(number)",
    state: state, draft: draft, head: head, base: base, headOwner: String(repo.prefix { $0 != "/" }),
    createdAt: iso(number),
    endedAt: state == .open ? nil : iso(1_000_000))
}

private func iso(_ seconds: Int) -> String {
  ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
}

/// A linear chain on `base`: PR n's head branch is "b<n>", and each PR after the first targets the head of the PR
/// before it.
func stackChain(_ numbers: ClosedRange<Int>, on base: String = "main", repo: String = "acme/widgets") -> [PRStack.Node]
{
  numbers.map { n in stackNode(n, head: "b\(n)", base: n == numbers.lowerBound ? base : "b\(n - 1)", repo: repo) }
}

/// The stack of the node numbered `current`. It fails the test when the nodes make no stack.
func prStack(_ current: Int, _ nodes: [PRStack.Node], defaultBranch: String = "main") throws -> PRStack {
  let node = try #require(nodes.first { $0.number == current })
  return try #require(PRStack.build(current: node, nodes: nodes, defaultBranch: defaultBranch))
}

extension HostedElement {
  /// Whether the label or the value contains `text`.
  func shows(_ text: String) -> Bool {
    label.contains(text) || (object.value(forKey: "accessibilityValue") as? String)?.contains(text) == true
  }
}

extension HostedView {
  func elements(showing text: String) -> [HostedElement] { elements.filter { $0.shows(text) } }

  /// The frame of the smallest element that shows `text`, because a container can repeat its child's text.
  func frame(showing text: String) -> CGRect? {
    elements(showing: text).compactMap(\.frame).min { $0.width * $0.height < $1.width * $1.height }
  }
}
