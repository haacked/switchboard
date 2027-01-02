import AppKit
import SwiftUI
import SwitchboardCore

/// What a reference's hover card says. Before the first answer it has the
/// header from the reference and a loading line. When GitHub has no such item
/// it has the header and `notFound`. After a failure it has the header and the
/// error.
struct ReferenceCardContent: Equatable {
  enum Tone: Equatable {
    case green, purple, red, gray
  }

  struct Chip: Equatable {
    var text: String
    var tone: Tone
  }

  struct Row: Equatable, Identifiable {
    var id: String
    var name: String
    var state: AttentionState
  }

  static let maxLabels = 6
  static let notFound = "Not found, or your GitHub token can't see it."

  var repo: String
  var number: Int
  var title: String?
  var chip: Chip?
  /// The author and the times, as `by <author> · opened <ago> ago · updated <ago> ago`.
  var meta: String?
  /// The first `maxLabels` labels.
  var labels: [String] = []
  /// How many labels `labels` leaves out.
  var extraLabels = 0
  /// A PR's checks, review, and mergeability, only while it is open.
  var prLines: [String] = []
  /// The sessions that work on the item, as `ReferenceSessions` finds them.
  var sessions: [Row]
  var loading = false
  var message: String?

  init(_ ref: GitHubRef, load: ReferenceLoad?, sessions: [SessionSummary], now: Int64) {
    repo = ref.repo
    number = ref.number
    self.sessions = ReferenceSessions.matching(ref, in: sessions).map { Row(id: $0.id, name: $0.name, state: $0.state) }
    switch load {
    case nil, .loading?: loading = true
    case .notFound?: message = Self.notFound
    case .failed(let error)?: message = error
    case .loaded(let d)?:
      repo = d.repo
      number = d.number
      title = d.title
      chip = Self.chip(d)
      let meta = (d.author.map { ["by \($0)"] } ?? []) + ages(opened: d.createdAt, updated: d.updatedAt, now: now)
      self.meta = meta.isEmpty ? nil : meta.joined(separator: " · ")
      labels = Array(d.labels.prefix(Self.maxLabels))
      extraLabels = (d.labelCount ?? d.labels.count) - labels.count
      if d.kind == .pr, d.state == .open { prLines = Self.prLines(d) }
    }
  }

  private static func chip(_ d: ReferenceDetails) -> Chip {
    switch (d.kind, d.state) {
    case (.issue, .open): Chip(text: "Open issue", tone: .green)
    case (.issue, _): Chip(text: "Closed issue", tone: .purple)
    case (.pr, .open):
      Chip(text: d.draft ? "Draft pull request" : "Open pull request", tone: .pullRequest(.open, draft: d.draft))
    case (.pr, .merged): Chip(text: "Merged pull request", tone: .pullRequest(.merged, draft: false))
    case (.pr, .closed): Chip(text: "Closed pull request", tone: .pullRequest(.closed, draft: false))
    }
  }

  private static func prLines(_ d: ReferenceDetails) -> [String] {
    let checks: String? =
      switch ChecksRollup(d.checks) {
      case .passed?: "Checks passing"
      case .failed?: "Checks failing"
      case .running?: "Checks running"
      case nil: nil
      }
    let review: String? =
      switch d.reviewDecision {
      case .approved?: "Approved"
      case .changesRequested?: "Changes requested"
      case .reviewRequired?: "Review required"
      case nil: nil
      }
    let mergeable: String? =
      switch d.mergeable {
      case .mergeable?: "No conflicts"
      case .conflicting?: "Conflicts"
      case .unknown?: "Checking mergeability"
      case .blocked?: "Blocked"
      case nil: nil
      }
    return [checks, review, mergeable].compactMap { $0 }
  }
}

/// A reference's hover card. It asks sbd for the details each time it opens,
/// and shows the last answer until the new one comes. It observes the model
/// for its session rows.
struct ReferenceCardView: View {
  @ObservedObject var model: BoardModel
  @ObservedObject var store: ReferenceStore
  let ref: GitHubRef

  init(model: BoardModel, ref: GitHubRef) {
    self.model = model
    store = model.references
    self.ref = ref
  }

  var body: some View {
    let c = ReferenceCardContent(ref, load: store.details[ref.key], sessions: model.allSessions, now: nowMs())
    VStack(alignment: .leading, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(header(c)).secondaryCaption()
        // The title is plain, so no card opens inside the card.
        if let title = c.title { Text(verbatim: title).font(TypeScale.heading.font).lineLimit(2) }
        if let meta = c.meta { Text(verbatim: meta).secondaryCaption().lineLimit(1) }
      }
      if let chip = c.chip {
        Text(verbatim: chip.text)
          .pill(chip.tone.color, size: .regular)
      }
      if !c.labels.isEmpty {
        WrappingRow(spacing: 4) {
          ForEach(c.labels, id: \.self) { label in
            Text(verbatim: label).captionFont().padding(.horizontal, 6).padding(.vertical, 2)
              .background(Capsule().strokeBorder(Surface.line))
          }
          if c.extraLabels > 0 { Text(verbatim: "+\(c.extraLabels)").secondaryCaption() }
        }
      }
      if !c.prLines.isEmpty {
        Text(verbatim: c.prLines.joined(separator: " · ")).captionFont()
      }
      if c.loading {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text("Loading…").secondaryCaption()
        }
      }
      if let message = c.message {
        Text(verbatim: message).secondaryCaption().fixedSize(horizontal: false, vertical: true)
      }
      if !c.sessions.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(c.sessions) { row in
            HStack(spacing: 6) {
              StateBadge(state: row.state)
              Text(link(row.name, to: SessionLink.url(for: row.id))).lineLimit(1)
            }
          }
        }
      }
    }
    .hoverCardFrame()
    .task(id: ref.key) { model.loadReference(ref) }
  }

  /// `owner/name #N`, linked to the item on GitHub.
  private func header(_ c: ReferenceCardContent) -> AttributedString {
    link("\(c.repo) #\(c.number)", to: ref.url)
  }

  private func link(_ text: String, to url: URL) -> AttributedString {
    var part = AttributedString(text)
    part.link = url
    return part
  }
}

extension ReferenceCardContent.Tone {
  var color: Color {
    switch self {
    case .green: Hue.greenText
    case .purple: Hue.purple
    case .red: ProblemTone.failed.text
    case .gray: Ink.secondary
    }
  }
}

/// What a link in text refers to, for its hover card.
enum Referent: Hashable, Sendable {
  case github(GitHubRef)
  case session(SessionLink.Target)

  /// One key per item, whatever case or form the text wrote it in. Each case's keys start with the case's name, so
  /// two kinds never share a key.
  var key: String {
    switch self {
    case .github(let ref): "github:\(ref.key)"
    case .session(let target): "session:\(target.text)"
    }
  }
}

/// The reference card's id. Two references to one item are one card, whatever case or form each was written in. The
/// card shows the reference that opened it.
struct ReferenceCardID: Hashable, Sendable {
  let referent: Referent

  static func == (a: ReferenceCardID, b: ReferenceCardID) -> Bool { a.referent.key == b.referent.key }
  func hash(into hasher: inout Hasher) { hasher.combine(referent.key) }
}

/// `opened <ago> ago` and `updated <ago> ago`, each left out when its ISO 8601 time is missing or doesn't parse.
func ages(opened: String?, updated: String?, now: Int64 = nowMs()) -> [String] {
  [("opened", opened), ("updated", updated)].compactMap { verb, time in
    time.flatMap(Transcript.milliseconds).map { "\(verb) \(ago($0, now: now)) ago" }
  }
}

extension ReferenceCardContent.Tone {
  /// The tone of a PR in `state`, as the reference card's chip and the stack popover's glyph show it.
  static func pullRequest(_ state: PRState, draft: Bool) -> Self {
    switch state {
    case .open: draft ? .gray : .green
    case .merged: .purple
    case .closed: .red
    }
  }
}
