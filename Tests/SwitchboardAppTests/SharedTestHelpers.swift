import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

extension CustomTestStringConvertible where Self: RawRepresentable, Self.RawValue == String {
  var testDescription: String { rawValue }
}

/// One case of a parameterized test, described by the name of the test it stands for.
struct Named<Value: Sendable>: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let value: Value

  init(_ name: String, _ value: Value) {
    testDescription = name
    self.value = value
  }
}

/// Waits long enough for main-actor work that a finished call queued, or for a request that should not come. A
/// result that should be dropped shows no change to wait for, so these tests wait a fixed time.
@MainActor func pause() async { try? await Task.sleep(nanoseconds: 200_000_000) }

@MainActor
func inboxModel(focus: String) -> BoardModel {
  let model = appliedModel([needsItem("a"), needsItem("b"), needsItem("c")])
  model.send = { _, _ in .null }
  model.show(.inbox)
  model.inboxFocus = focus
  return model
}

/// A PostHog session, a haacked one, and another PostHog one, under All Orgs.
@MainActor
func twoOrgs() -> BoardModel {
  let model = orgFilterModel(OrgFilter())
  model.apply(
    .success([
      orgSession("ph1", "PostHog/posthog"), orgSession("hk", "haacked/switchboard"),
      orgSession("ph2", "PostHog/posthog-js"),
    ]), followups: nil)
  return model
}

/// The sidebar as "state: id, >child" lines.
@MainActor
func shown(_ model: BoardModel) -> [String] {
  model.sidebarGroups.map { group in
    let label =
      switch group.key {
      case .state(let state): "\(state)"
      case .paused: "paused"
      }
    return "\(label): " + group.rows.map { String(repeating: ">", count: $0.depth) + $0.id }.joined(separator: ",")
  }
}

/// A paused session as sbd's summary shows it. It has an Inbox item only in a state that the Inbox lists.
func pausedItem(
  _ id: String, state: AttentionState = .waiting, woke: String? = nil, due: PauseDue? = nil, until: Wait? = nil
) -> SessionSummary {
  var s = needsItem(id, state: state)
  if !AttentionState.inbox.contains(state) { s.triage = nil }
  s.pause = Pause(by: .you, since: 0, until: until)
  s.pauseWake = woke
  s.pauseDue = due
  return s
}

func ofKind(_ kind: SessionKind, live: Bool = true) -> SessionSummary {
  var s = needsItem("s1")
  s.kind = kind
  s.live = live
  return s
}

func named(_ s: SessionSummary, _ name: String) -> SessionSummary {
  var s = s
  s.name = name
  return s
}

func group(_ id: String, _ sessions: [String]) -> GroupSummary {
  GroupSummary(SessionGroup(id: id, name: id, created: 0), sessions: sessions)
}

/// The segment whose text reads `text`, from `segments`.
func segment(
  reading text: String, _ segments: [InlineText.Segment], sourceLocation: SourceLocation = #_sourceLocation
) throws -> InlineText.Segment {
  try #require(
    segments.first { String($0.text.characters) == text }, "segments: \(segments.map(\.text))",
    sourceLocation: sourceLocation)
}

func referents(_ segments: [InlineText.Segment]) -> [Referent] { segments.compactMap(\.reference?.referent) }

/// Counts the requests that `model` sends. Each request answers `.null`.
@MainActor
func countingSends(_ model: BoardModel) -> Counter {
  let sent = Counter()
  model.send = { _, _ in
    sent.increment()
    return .null
  }
  return sent
}

/// Runs the Delete All Done check and gives the plan that the confirmation shows. It records an issue at the
/// caller and gives nil when the check does not finish.
@MainActor
func checkedDonePlan(_ model: BoardModel, sourceLocation: SourceLocation = #_sourceLocation) async -> RemovalPlan? {
  model.checkDoneRemoval()
  await settle { if case .confirming = model.doneRemoval { true } else { false } }

  guard case .confirming(let shown, _) = model.doneRemoval else {
    Issue.record("the check did not finish", sourceLocation: sourceLocation)
    return nil
  }
  return shown
}

/// A window that stays alive when it closes, with a small anchor view near its top left corner.
@MainActor
func anchoredWindow() -> (NSWindow, NSView) {
  let window = NSWindow(
    contentRect: NSRect(x: 200, y: 200, width: 400, height: 300), styleMask: [.titled], backing: .buffered,
    defer: false)
  window.isReleasedWhenClosed = false
  let anchor = NSView(frame: NSRect(x: 20, y: 250, width: 40, height: 14))
  window.contentView?.addSubview(anchor)
  return (window, anchor)
}

extension NSView {
  /// The view as it draws now, also in a window that is never shown.
  func picture() throws -> Data {
    layoutSubtreeIfNeeded()
    let bitmap = try #require(bitmapImageRepForCachingDisplay(in: bounds))
    cacheDisplay(in: bounds, to: bitmap)
    return try #require(bitmap.tiffRepresentation)
  }
}
