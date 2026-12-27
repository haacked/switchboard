import AppKit
import SwiftUI
import SwitchboardCore

/// Tests pass a named pasteboard so that they leave the user's clipboard alone. The HTML import that makes the
/// RTF runs only on the main thread.
@MainActor
enum DraftCopy {
  @discardableResult
  static func copy(_ markdown: String, to pasteboard: NSPasteboard = .general) -> Bool {
    copy(.markdown(markdown), to: pasteboard)
  }

  /// Writes Markdown as rich text: an HTML page, RTF made from that page, and plain text without Markdown syntax.
  /// An app such as Slack that pastes rich text then gets links instead of `[text](url)`. Returns whether the
  /// pasteboard took the write.
  @discardableResult
  static func copy(_ source: MarkdownCopy.Source, to pasteboard: NSPasteboard = .general) -> Bool {
    let html = MarkdownCopy.html(source)
    // The HTML import takes time, so the pasteboard gets the three types in one write after it.
    let item = NSPasteboardItem()
    item.setString(html, forType: .html)
    if let rtf = rtf(fromHTML: html) { item.setData(rtf, forType: .rtf) }
    item.setString(MarkdownCopy.plainText(source), forType: .string)
    pasteboard.clearContents()
    return pasteboard.writeObjects([item])
  }

  /// Writes the text as written, as plain text only. Code and session links copy this way, because a person
  /// pastes them into a session or a file. Returns whether the pasteboard took the write.
  @discardableResult
  static func copyPlain(_ text: String, to pasteboard: NSPasteboard = .general) -> Bool {
    pasteboard.clearContents()
    return pasteboard.setString(text, forType: .string)
  }

  /// Writes the image as a file with its name and as its own bytes under their type. A paste into a message field then
  /// attaches the same file, where a picture of it would lose its name, its format, and every frame but the first.
  /// Returns false, and leaves the pasteboard as it was, when it can't write the file.
  @discardableResult
  static func copy(_ image: MessageField.Draft.Image, to pasteboard: NSPasteboard = .general) -> Bool {
    guard let file = copiedFile(image) else { return false }
    let item = NSPasteboardItem()
    item.setString(file.absoluteString, forType: .fileURL)
    if let type = Attachments.kind(of: image.data)?.pasteboardType { item.setData(image.data, forType: type) }
    pasteboard.clearContents()
    return pasteboard.writeObjects([item])
  }

  /// The folder of the last copied image's file.
  private static var copiedFolder: URL?

  /// Writes the image to a file with its name, in a folder of its own that only the user can read, and removes the
  /// file of the copy before it. Returns nil when it can't write the file.
  private static func copiedFile(_ image: MessageField.Draft.Image) -> URL? {
    let files = FileManager.default
    if let copiedFolder { try? files.removeItem(at: copiedFolder) }
    let folder = files.temporaryDirectory.appendingPathComponent("switchboard-copied-image-\(UUID().uuidString)")
    // A name from the saved drafts can hold a path.
    let file = folder.appendingPathComponent((image.name as NSString).lastPathComponent)
    do {
      try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      copiedFolder = folder
      try image.data.write(to: file)
    } catch {
      try? files.removeItem(at: folder)
      return nil
    }
    return file
  }

  /// The HTML import otherwise sets Times Roman and Courier, which an app such as TextEdit pastes from the RTF.
  /// Only the RTF gets the fonts, so a paste of the HTML takes the destination's fonts. Named families keep a private
  /// system font name out of the RTF's font table.
  private static let rtfStyle =
    #"<style>body{font-family:"Helvetica Neue",Helvetica,sans-serif;font-size:13px}"#
    + #"code{font-family:Menlo,monospace}</style>"#

  private static func rtf(fromHTML html: String) -> Data? {
    let html = html.replacingOccurrences(of: "</head>", with: rtfStyle + "</head>")
    let options: [NSAttributedString.DocumentReadingOptionKey: Any] = [
      .documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue,
    ]
    guard let text = try? NSAttributedString(data: Data(html.utf8), options: options, documentAttributes: nil)
    else { return nil }
    return text.rtf(from: NSRange(location: 0, length: text.length), documentAttributes: [:])
  }
}

/// Drafts of an Inbox message, each in a quote with a copy button. A draft that names a GitHub comment to
/// reply to is an editable field with its own Post button. An empty list draws nothing.
struct DraftsSection: View {
  let session: SessionSummary
  let item: TriageItem
  let drafts: [InboxDraft]

  var body: some View {
    if !drafts.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        SectionTitle(text: drafts.count == 1 ? "Draft" : "Drafts")
        ForEach(Array(drafts.enumerated()), id: \.offset) { _, draft in
          DraftEntry(session: session, item: item, draft: draft)
        }
      }
    }
  }

  static func usesReplyView(_ draft: InboxDraft, in item: TriageItem) -> Bool {
    draft.replyTo != nil && item.showsCardDrafts
  }
}

/// One draft of an Inbox message, in the Drafts section or in the review
/// thread that it answers. Both places edit the same field, so an edit carries
/// over when the draft moves between them.
struct DraftEntry: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let item: TriageItem
  let draft: InboxDraft

  var body: some View {
    if DraftsSection.usesReplyView(draft, in: item) {
      DraftReplyView(
        session: session.id, ref: item.draftRef, draft: draft,
        field: model.replyField(session: session.id, ref: item.draftRef, number: draft.number)
      )
      .id("\(item.draftRef)/\(draft.number)")
    } else {
      DraftView(draft: draft)
    }
  }
}

struct DraftView: View {
  let draft: InboxDraft

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if let label = draft.label { Text(label).font(.caption.bold()).foregroundStyle(.secondary) }
      DraftQuote(text: draft.text, plainOnly: Self.copiesPlain(draft))
      if let caption = DraftReplyView.mode(for: draft).caption { DraftCaption(text: caption) }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(draft.label.map { "Draft: \($0)" } ?? "Draft")
  }

  /// A reply to a GitHub comment pastes into GitHub, which renders Markdown, so its copy keeps the source.
  static func copiesPlain(_ draft: InboxDraft) -> Bool { draft.replyTo != nil }
}

/// A draft reply to a GitHub comment: the comment it answers, the user's edit of the session's text, and the
/// button that posts it as the user. Post has no keyboard shortcut, so only a click posts.
struct DraftReplyView: View {
  enum Mode: Equatable {
    /// The draft only copies. A reason says why its target can't take a post.
    case copyOnly(reason: String?)
    case checking
    case unresolved(error: String)
    /// The field posts. A failed post's error says why GitHub refused it.
    case editable(error: String?)
    case posting
    /// sbd can't tell whether GitHub got the reply. `thread` is the comment that it answers.
    case unknown(error: String, thread: String)
    case posted(text: String, url: String)

    /// The line under the draft that says what it waits for, or why it only copies.
    var caption: String? {
      switch self {
      case .copyOnly(let reason): reason
      case .checking: "Checking the comment on GitHub…"
      case .unknown: "sbd can't tell whether GitHub got the reply. Check again looks for it in the thread."
      default: nil
      }
    }

    var error: String? {
      switch self {
      case .unresolved(let error), .unknown(let error, _): error
      case .editable(let error): error
      default: nil
      }
    }

    var showsPostButton: Bool {
      switch self {
      case .copyOnly, .posted: false
      default: true
      }
    }

    /// sbd's `draft-post` accepts only a ready or a failed draft.
    var canPost: Bool {
      if case .editable = self { return true }
      return false
    }

    var checksAgain: Bool {
      switch self {
      case .unresolved, .unknown: true
      default: false
      }
    }

    /// A posting or unknown draft keeps its field read-only. The field shows the app's stored text, which is not
    /// always what sbd sent: `sb draft post --text` sends other text.
    var fieldEditable: Bool {
      switch self {
      case .checking, .unresolved, .editable: true
      default: false
      }
    }
  }

  /// `unknown` shows the field's text, because sbd's state doesn't carry the text that it sent. `posting` is the
  /// app's own request for the draft. sbd's state reaches the app one refresh after the press, so that request
  /// locks a postable field first.
  static func mode(for draft: InboxDraft, posting: Bool = false) -> Mode {
    let mode = mode(of: draft.post)
    return posting && draft.post.postable != nil ? .posting : mode
  }

  /// Post is on only for a postable draft whose text has more than blank lines. sbd accepts the same drafts.
  static func postEnabled(_ mode: Mode, text: String) -> Bool {
    mode.canPost && !TriageDrafts.trimBlankLines(text).isEmpty
  }

  private static func mode(of post: DraftPost) -> Mode {
    switch post {
    case .copyOnly(let reason): .copyOnly(reason: reason)
    case .checking: .checking
    case .unresolved(let error): .unresolved(error: error)
    case .ready: .editable(error: nil)
    case .failed(_, let error): .editable(error: error)
    case .posting: .posting
    case .unknown(let target, let error): .unknown(error: error, thread: target.url)
    case .posted(_, let url, let text): .posted(text: text, url: url)
    }
  }

  @EnvironmentObject var model: BoardModel
  let session: String
  let ref: String
  let draft: InboxDraft
  @ObservedObject var field: MessageField.Draft

  private var key: String { MessageDrafts.replyKey(session: session, ref: ref, number: draft.number) }

  private var mode: Mode { Self.mode(for: draft, posting: model.postingDrafts.contains(key)) }

  /// A refusal that sbd didn't record shows until sbd's state changes.
  private var shownError: String? { model.draftErrors[key] ?? mode.error }

  private var target: ResolvedTarget? { draft.post.target }

  var body: some View {
    let mode = mode
    Group {
      switch mode {
      case .copyOnly:
        DraftView(draft: draft)
      case .posted(let text, let url):
        posted(text: text, url: url)
      default:
        editor(mode)
      }
    }
    .onAppear {
      // An emptied field starts again with the session's text when it next appears.
      _ = model.replyDraft(
        session: session, ref: ref, number: draft.number, initial: draft.text, label: draft.label,
        url: MessageDrafts.link(of: draft))
    }
    .onChange(of: draft.post) {
      model.draftErrors[key] = nil
      if case .posted = draft.post { AccessibilityNotification.Announcement("Posted to GitHub").post() }
    }
    // A refused post leaves the field as it was, so VoiceOver would say nothing.
    .onChange(of: shownError) {
      // KeptDraftView shows and announces the error of a reply that is kept while its item still lists the draft.
      if model.keptDrafts.contains(where: { $0.key == key }) { return }
      if let error = shownError { AccessibilityNotification.Announcement(error).post() }
    }
  }

  private func posted(text: String, url: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if let label = draft.label { Text(label).font(.caption.bold()).foregroundStyle(.secondary) }
      DraftQuote(text: text, plainOnly: DraftView.copiesPlain(draft))
      if let destination = URL(string: url) {
        Link(destination: destination) { Label("Posted to GitHub", systemImage: "checkmark.circle.fill") }
          .font(.callout)
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(draft.label.map { "Posted reply: \($0)" } ?? "Posted reply")
  }

  private func editor(_ mode: Mode) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      if let label = draft.label { Text(label).font(.caption.bold()).foregroundStyle(.secondary) }
      if let target { targetLine(target) }
      DraftEditor(
        text: $field.text, editable: mode.fieldEditable, plainOnly: DraftView.copiesPlain(draft),
        accessibilityLabel: target.map { "Reply to @\($0.author)" } ?? "Reply")
      if let error = shownError { DraftErrorLabel(text: error) }
      if let caption = mode.caption { DraftCaption(text: caption) }
      buttons(mode)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(draft.label.map { "Draft reply: \($0)" } ?? "Draft reply")
  }

  /// "Replies to @ann on a.swift line 3: ‘NOT over AND’", with the author linked to the comment.
  private func targetLine(_ target: ResolvedTarget) -> some View {
    var author = AttributedString("@\(target.author)")
    author.link = URL(string: target.url)
    var line = AttributedString("Replies to ") + author + AttributedString(" \(target.place)")
    if !target.excerpt.isEmpty { line += AttributedString(": ‘\(target.excerpt)’") }
    return Text(line).font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .textSelection(.enabled)
  }

  private func buttons(_ mode: Mode) -> some View {
    WrappingRow(spacing: 8) {
      if mode == .posting {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text("Posting…").foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
      }
      if mode.showsPostButton {
        Button("Post") { model.postDraft(session, ref: ref, number: draft.number, text: field.text) }
          .disabled(!Self.postEnabled(mode, text: field.text))
          .help("Post the text above to GitHub as you")
          .accessibilityLabel(target.map { "Post reply to \($0.author)" } ?? "Post reply")
          .accessibilityHint("Posts the text above to GitHub as you")
      }
      if mode.checksAgain {
        let checking = model.checkingDrafts.contains(key)
        Button(checking ? "Checking…" : "Check again") { model.checkDraft(session, ref: ref, number: draft.number) }
          .disabled(checking)
          .accessibilityHint(
            target == nil ? "Reads the comment on GitHub again" : "Looks for the reply in the thread on GitHub")
      }
      if case .unknown(_, let thread) = mode, let destination = URL(string: thread) {
        Link("Open the thread", destination: destination)
      }
      if mode.fieldEditable, field.text != draft.text {
        Button("Use the session's text") { field.text = draft.text }
          .accessibilityHint("Replaces your edit with the text that the session drafted")
      }
    }
  }
}

struct DraftErrorLabel: View {
  let text: String

  var body: some View {
    Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
      .fixedSize(horizontal: false, vertical: true)
      .textSelection(.enabled)
  }
}

struct DraftCaption: View {
  let text: String

  var body: some View {
    Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
  }
}

/// A draft's Markdown beside a quote bar, on a rounded background, with a copy button.
struct DraftQuote: View {
  /// A taller draft scrolls inside the quote, so the Action stays near the Summary.
  static let maxHeight: CGFloat = 240

  let text: String
  /// Copies the text as written, without rich text.
  let plainOnly: Bool
  /// Draws the text as written, without its Markdown or the names of the sessions in it.
  var verbatim = false
  var copyLabel = DraftCopyButton.draftLabel

  var body: some View {
    HStack(spacing: 0) {
      QuoteBar()
      ScrollView {
        // The trailing padding leaves room for the copy button.
        Group {
          if verbatim { Text(verbatim: text).textSelection(.enabled) } else { MarkdownView(text: text) }
        }
        .padding(.leading, 10)
        .padding(.trailing, 36)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(maxHeight: Self.maxHeight)
      .fixedSize(horizontal: false, vertical: true)
    }
    .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
    .clipShape(RoundedRectangle(cornerRadius: 6))
    .overlay(alignment: .topTrailing) {
      DraftCopyButton(text: text, plainOnly: plainOnly, accessibilityLabel: copyLabel).padding(6)
    }
  }
}

/// An editable draft beside a quote bar, on a rounded background, with a copy button.
struct DraftEditor: View {
  static let height: CGFloat = 120

  @Binding var text: String
  let editable: Bool
  /// Copies the text as written, without rich text.
  var plainOnly = false
  let accessibilityLabel: String

  var body: some View {
    HStack(spacing: 0) {
      QuoteBar()
      // The trailing padding leaves room for the copy button.
      TextEditor(text: $text)
        .font(.body)
        .scrollContentBackground(.hidden)
        .disabled(!editable)
        .padding(.leading, 6)
        .padding(.trailing, 36)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height)
        .accessibilityLabel(accessibilityLabel)
    }
    .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
    .clipShape(RoundedRectangle(cornerRadius: 6))
    .overlay(alignment: .topTrailing) { DraftCopyButton(text: text, plainOnly: plainOnly).padding(6) }
  }
}

struct DraftCopyButton: View {
  static let copiedSeconds = 1.5
  static let draftLabel = "Copy draft"
  /// The label of the button on a quote, in the terminal and in Markdown.
  static let quoteLabel = "Copy quote"

  enum Content: Equatable {
    /// Text that copies as written, without rich text, as a code block's copy does.
    case exact(String)
    case rich(MarkdownCopy.Source)
    case image(MessageField.Draft.Image)
  }

  let content: Content
  var help = "Copy the draft's text"
  let accessibilityLabel: String
  @Environment(\.copyPasteboard) private var pasteboardName
  @State private var copied = false
  /// Counts the clicks, so that only the latest click's timer ends the "Copied" label.
  @State private var clicks = 0

  /// The button on a draft's Markdown. `plainOnly` copies the text as written.
  init(text: String, plainOnly: Bool = false, accessibilityLabel: String = Self.draftLabel) {
    content = plainOnly ? .exact(text) : .rich(.markdown(text))
    self.accessibilityLabel = accessibilityLabel
  }

  private init(_ content: Content, help: String, accessibilityLabel: String) {
    self.content = content
    self.help = help
    self.accessibilityLabel = accessibilityLabel
  }

  /// The button on a Markdown quote, which copies the blocks and the alert that the view draws for the quote.
  static func quote(_ blocks: [MarkdownBlock], alert: MarkdownBlock.AlertKind?) -> Self {
    Self(.rich(.quote(blocks, alert: alert)), help: "Copy the quote's text", accessibilityLabel: quoteLabel)
  }

  /// The button on text that the user typed, which copies it as written.
  static func typed(_ text: String) -> Self {
    Self(.exact(text), help: "Copy the text that you typed", accessibilityLabel: "Copy text")
  }

  /// The button beside a Markdown Mermaid diagram, which copies its source.
  static func diagram(_ source: String) -> Self {
    Self(.exact(source), help: "Copy the diagram's Mermaid source", accessibilityLabel: "Copy diagram source")
  }

  /// The button on an image that a message field held.
  static func image(_ image: MessageField.Draft.Image) -> Self {
    Self(.image(image), help: "Copy the image", accessibilityLabel: "Copy image \(image.name)")
  }

  var body: some View {
    Button {
      let pasteboard = NSPasteboard(name: pasteboardName)
      copied =
        switch content {
        case .exact(let text): DraftCopy.copyPlain(text, to: pasteboard)
        case .rich(let source): DraftCopy.copy(source, to: pasteboard)
        case .image(let image): DraftCopy.copy(image, to: pasteboard)
        }
      guard copied else { return }
      clicks += 1
      let click = clicks
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.copiedSeconds) {
        if clicks == click { copied = false }
      }
    } label: {
      if copied {
        Label("Copied", systemImage: "checkmark").labelStyle(.titleAndIcon)
      } else {
        Label("Copy", systemImage: "doc.on.doc").labelStyle(.iconOnly)
      }
    }
    .buttonStyle(.borderless)
    .controlSize(.small)
    .padding(.horizontal, 6)
    .padding(.vertical, 3)
    .background(Capsule().fill(.background.opacity(0.85)))
    .help(help)
    .accessibilityLabel(copied ? "Copied" : accessibilityLabel)
  }
}

extension EnvironmentValues {
  /// The pasteboard that a draft's copy button writes to. Tests name their own, so they leave the clipboard alone.
  @Entry var copyPasteboard = NSPasteboard.Name.general
}
