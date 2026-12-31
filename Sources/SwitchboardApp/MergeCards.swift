import SwiftUI
import SwitchboardCore

extension SessionSummary {
  var enqueues: Bool { pr?.mergeMethod?.enqueues == true }

  /// The base branch of the session's open PR while the PR conflicts with
  /// it and a claude can merge it in, else nil. A working session gets nil,
  /// so a second click can't queue the same merge for another turn.
  var mergeBase: String? {
    runsClaude && state != .working && pr?.state == .open && pr?.mergeable == .conflicting ? pr?.base : nil
  }

  var mergeVerb: String { (pr?.mergeMethod ?? .merge).verb }

  var prRef: String { pr?.numberLabel ?? "the PR" }

  /// The PR and the session that a card button's VoiceOver label names.
  /// Every Board card shows the same buttons, and these names tell them apart.
  var prOfSession: String { "\(prRef) of \(name)" }

  var mergeButtonLabel: String { "\(mergeVerb) \(prOfSession)" }

  func mergeBaseButtonLabel(base: String) -> String { "Merge \(base) into \(prOfSession)" }

  /// The Ready to merge sessions that Merge All merges or enqueues from this
  /// session's card: this one first, then the others, oldest first.
  func readyToMergeSessions(all: [SessionSummary]) -> [SessionSummary] {
    guard canMerge else { return [] }
    let others = all.filter { $0.id != id && $0.canMerge }.sorted { $0.since < $1.since }
    return [self] + others
  }
}

/// The batch button's title, by how the sessions' repositories merge.
func mergeBatchTitle(_ sessions: [SessionSummary]) -> String {
  if sessions.allSatisfy(\.enqueues) { return "Enqueue All" }
  if sessions.contains(where: \.enqueues) { return "Merge and Enqueue All" }
  return "Merge All"
}

/// The batch confirmation's line for the session's PR. A PR whose review has
/// amber rows names them after "check first". nil without a PR.
func mergeBatchLine(_ session: SessionSummary) -> String? {
  guard let pr = session.pr else { return nil }
  let line = "\(session.mergeVerb) #\(pr.number) \(pr.title) (\(pr.repo))"
  let amber = (session.triage?.review?.amberLines ?? []).map { Triage.uncapitalized($0.title) }
  return amber.isEmpty ? line : "\(line); check first: \(amber.joined(separator: ", "))"
}

/// The batch's heading: how many PRs are ready, and how many of them have
/// amber review rows. A PR whose item has no review is not counted as amber.
func mergeBatchHeader(_ sessions: [SessionSummary]) -> String {
  let header = "\(sessions.count) PRs are ready to merge"
  switch sessions.filter({ $0.triage?.review?.amberLines.isEmpty == false }).count {
  case 0: return header
  case 1: return "\(header), 1 needs a look"
  case let n: return "\(header), \(n) need a look"
  }
}

/// gh's error from a failed merge, or nothing.
struct MergeNote: View {
  let session: SessionSummary
  @Environment(\.backgroundProminence) private var prominence

  /// The failed tone is not readable on the emphasized selection of a Board card.
  static func color(emphasized: Bool) -> Color { emphasized ? Ink.onEmphasizedSelection : ProblemTone.failed.text }

  var body: some View {
    if let error = session.mergeError {
      CaptionNote(
        text: error, icon: "exclamationmark.triangle", style: Self.color(emphasized: prominence == .increased))
    }
  }
}

/// Merges or enqueues several PRs after one confirmation that lists each of
/// them with what happens to it and what to check first.
struct MergeBatch: View {
  @EnvironmentObject var model: BoardModel
  let sessions: [SessionSummary]
  @State private var confirming = false

  var body: some View {
    if sessions.count > 1 {
      let title = mergeBatchTitle(sessions)
      HStack {
        Text(mergeBatchHeader(sessions)).font(.headline)
        Spacer()
        Button("\(title)…") { confirming = true }
      }
      .confirmationDialog("\(title) \(sessions.count) PRs?", isPresented: $confirming) {
        Button(title) {
          let place = model.currentInboxItem.map { model.actionPlace($0) }
          for s in sessions { model.merge(s.id, place: place) }
        }
      } message: {
        Text(sessions.compactMap(mergeBatchLine).joined(separator: "\n"))
      }
    }
  }
}

/// The Merge or Enqueue button on a Ready to merge Board card. It asks first,
/// like the card's cleanup and delete buttons, because a merge can't be
/// undone.
struct MergeButton: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  @State private var confirming = false

  var body: some View {
    CardIconButton(
      systemImage: session.enqueues ? "tray.and.arrow.down" : "arrow.triangle.merge", label: session.mergeButtonLabel,
      help: session.enqueues ? "Add the PR to the merge queue…" : "Merge the PR with a merge commit…",
      disabled: model.merging.contains(session.id)
    ) {
      confirming = true
    }
    .confirmationDialog("\(session.mergeVerb) \(session.prRef)?", isPresented: $confirming) {
      Button(session.mergeVerb) { model.merge(session.id) }
    } message: {
      Text(session.pr.map { "\($0.title) (\($0.repo))" } ?? session.name)
    }
  }
}

/// Asks the session to merge its PR's base branch in and push, on a Board
/// card whose PR conflicts.
struct MergeBaseButton: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let base: String

  /// The item's own message when it offers the merge, which asks the session to pull first when its branch is behind.
  /// sbd matches that message to the conflict's rule on the item of a reply that asks.
  static func message(_ item: TriageItem?, base: String) -> String {
    let plain = Attention.mergeBaseMessage(base: base)
    // The rule's message ends as the plain one does. A turn's own option can share the label and ask for less.
    let tail = plain.dropFirst("Merge ".count)
    let offered = item?.options.first { $0.action == .send && $0.message?.hasSuffix(tail) == true }?.message
    return offered ?? plain
  }

  var body: some View {
    CardIconButton(
      systemImage: "arrow.triangle.2.circlepath", label: session.mergeBaseButtonLabel(base: base),
      help: "Ask the session to merge origin/\(base) in, resolve the conflicts, and push",
      disabled: model.sending.contains(session.id)
    ) {
      model.send(session.id, Self.message(session.triage, base: base), ref: session.triage?.ref)
    }
  }
}
