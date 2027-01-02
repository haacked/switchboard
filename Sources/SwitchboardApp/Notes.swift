import SwiftUI
import SwitchboardCore

/// What a session's note icon shows. Nil when the session has no notes.
struct NotesBadge {
  enum Tone {
    /// Only plain notes or resolved to-dos.
    case dimmed
    /// Open to-dos on a session that is not Done.
    case secondary
    /// Open to-dos on a Done session, which is when the user can act on them.
    case needsYou
  }

  let tone: Tone
  /// The open to-dos, in the order they were added.
  let open: [Note]
  /// The notes that are not to-dos, including rows without a kind.
  let plain: [Note]
  let resolved: [Note]

  private let total: Int

  init?(_ s: SessionSummary) {
    guard !s.notes.isEmpty else { return nil }
    open = s.notes.openTodos
    plain = s.notes.plainNotes
    resolved = s.notes.resolvedTodos
    total = s.notes.count
    tone = open.isEmpty ? .dimmed : s.state == .done ? .needsYou : .secondary
  }

  /// Nil below two, because one open to-do needs no number.
  var count: Int? { open.count >= 2 ? open.count : nil }

  var help: String {
    guard let first = open.first else { return Self.notes(total) }
    return open.count == 1 ? first.text : "\(first.text) and \(open.count - 1) more"
  }

  var accessibilityLabel: String {
    guard !open.isEmpty else { return Self.notes(total) }
    let todos = open.count == 1 ? "1 open to-do" : "\(open.count) open to-dos"
    return "\(todos): " + open.map(\.text).joined(separator: "; ")
  }

  var resolvedTitle: String { "\(resolved.count) resolved" }

  private static func notes(_ n: Int) -> String { n == 1 ? "1 note" : "\(n) notes" }
}

/// What a delete or remove confirmation says about the session's open to-dos.
/// The confirmation sends `ids` as `resolve`.
/// sbd therefore still refuses a to-do that was added after the confirmation read the session.
/// `id` lets `.sheet(item:)` keep a dialog's content while it closes.
struct TodoDeletion: Identifiable {
  let ids: [String]
  var id: [String] { ids }
  /// Nil when the session has no open to-do.
  let message: String?

  init(_ s: SessionSummary) {
    let open = s.openTodos
    ids = open.map(\.id)
    message =
      open.isEmpty
      ? nil
      : (open.count == 1 ? "This also resolves its open to-do:" : "This also resolves its \(open.count) open to-dos:")
        + open.map { "\n• \($0.text)" }.joined()
  }

  /// The destructive button's title. It names the to-dos the button resolves, then `verb`.
  func button(_ verb: String) -> String {
    switch ids.count {
    case 0: verb
    case 1: "Resolve 1 To-do and \(verb)"
    default: "Resolve \(ids.count) To-dos and \(verb)"
    }
  }

  /// Joins `message` and `rest` into one dialog message.
  func message(before rest: String) -> String { [message, rest].compactMap { $0 }.joined(separator: "\n\n") }
}

extension NotesBadge.Tone {
  var style: AnyShapeStyle {
    switch self {
    case .dimmed: AnyShapeStyle(.tertiary)
    case .secondary: AnyShapeStyle(.secondary)
    case .needsYou: AnyShapeStyle(AttentionState.needsYou.badgeText)
    }
  }
}

/// The note icon of a session with notes. A click opens the notes, where the
/// user resolves a to-do or adds a note. With `always`, the icon shows on a
/// session without notes too. The user can then add the first note.
struct NotesButton: View {
  let session: SessionSummary
  var always = false
  @State private var showing = false

  var body: some View {
    let badge = NotesBadge(session)
    if badge != nil || always {
      Button {
        showing = true
      } label: {
        HStack(spacing: 1) {
          Image(systemName: "note.text")
          if let count = badge?.count { Text("\(count)").captionFont(.bold) }
        }
      }
      .buttonStyle(.borderless)
      .foregroundStyle((badge?.tone ?? .dimmed).style)
      .accessibilityLabel(badge?.accessibilityLabel ?? "Add a note")
      .help(badge?.help ?? "Add a note or a to-do")
      .popover(isPresented: $showing, arrowEdge: .bottom) { NotesPopover(session: session).popoverSurface() }
    }
  }
}

/// The notes of session `id`, which a session row's context menu opens. The sheet reads the session from the model on
/// every update. A note added here therefore shows at once. The sheet closes when the session goes away.
struct NotesSheet: View {
  @EnvironmentObject var model: BoardModel
  let id: String
  let close: () -> Void
  /// The list scrolls past this height. A long list then never pushes the Done button off the sheet.
  static let maxListHeight: CGFloat = 480

  var body: some View {
    if let session = model.summary(id) {
      VStack(alignment: .leading, spacing: 0) {
        Text("Notes for \(model.sessionNames.name(id))").font(TypeScale.heading.font).padding([.horizontal, .top], 12)
        ScrollView { NotesPopover(session: session) }
          .frame(maxHeight: Self.maxListHeight)
          .fixedSize(horizontal: false, vertical: true)
        HStack {
          Spacer()
          Button("Done", action: close).keyboardShortcut(.cancelAction)
        }
        .padding([.horizontal, .bottom], 12)
      }
    } else {
      Color.clear.frame(width: 1, height: 1).onAppear(perform: close)
    }
  }
}

struct NotesPopover: View {
  let session: SessionSummary

  var body: some View { NotesList(session: session).padding(12).frame(width: 340).referenceRepo(session) }
}

/// The text in a session's "Add a note" field and the state of its To-do checkbox. `BoardModel` keeps one per
/// session, so it outlives each view that shows the field.
final class NoteDraft: ObservableObject {
  @Published var text = ""
  @Published var todo = false

  /// What the field sends, without the space around it.
  var clean: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// Empties the field once sbd has added `note`. Text typed since then stays, and so does a checkbox changed since
  /// then.
  func added(_ note: String, todo added: Bool) {
    guard clean == note else { return }
    text = ""
    if todo == added { todo = false }
  }
}

/// A session's open to-dos, plain notes, and resolved to-dos, and a field that adds a note.
struct NotesList: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  @State private var showingResolved = false

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let badge = NotesBadge(session) {
        ForEach(badge.open, id: \.id) { note in
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            NoteRow(note: note)
            Spacer(minLength: 0)
            Button("Resolve") { model.resolveNote(session.id, note: note.id) }
              .help("Mark the to-do done. It stays in the notes as resolved.")
              .accessibilityLabel("Resolve: \(note.text)")
          }
        }
        ForEach(badge.plain, id: \.id) { NoteRow(note: $0) }
        if !badge.resolved.isEmpty {
          DisclosureGroup(badge.resolvedTitle, isExpanded: $showingResolved) {
            VStack(alignment: .leading, spacing: 8) {
              ForEach(badge.resolved, id: \.id) { NoteRow(note: $0).foregroundStyle(.secondary) }
            }
            .padding(.top, 4)
          }
        }
        Divider().surfaceLine()
      }
      NoteField(session: session.id, draft: model.noteDraft(for: session.id))
    }
  }
}

private struct NoteField: View {
  @EnvironmentObject var model: BoardModel
  let session: String
  @ObservedObject var draft: NoteDraft

  var body: some View {
    HStack(spacing: 8) {
      TextField("Add a note", text: $draft.text).onSubmit(add)
      Toggle("To-do", isOn: $draft.todo)
        .toggleStyle(.checkbox)
        .help("A to-do is a task for you. Deleting the session asks you to resolve it first.")
    }
  }

  private func add() {
    let clean = draft.clean
    guard !clean.isEmpty else { return }
    // A failed request keeps the text. The user can then send it again.
    let todo = draft.todo
    model.addNote(session, text: clean, todo: todo) { [draft] in draft.added(clean, todo: todo) }
  }
}

/// A note's text, and who added it how long ago.
struct NoteRow: View {
  let note: Note

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      MarkdownView(text: note.text)
      Text("\(note.by.rawValue) · \(ago(note.t)) ago").secondaryCaption()
    }
  }
}
