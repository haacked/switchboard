import SwiftUI
import SwitchboardCore

/// What an approval sheet asks about: an offer that sbd made, or an installed extension that needs an approval. It
/// holds all that Approve sends, so a newer listing or offer changes neither the sheet nor the approval.
struct ExtensionReview: Identifiable {
  /// One value under its section's title. Only the title is the app's own text.
  struct Row: Equatable {
    var section: String
    var text: String
    var mark: ExtensionPermissions.Change.Mark = .same

    /// Whether the box around the text would look empty.
    var isBlank: Bool { text.allSatisfy(\.isWhitespace) }

    static let maxPart = (lines: 100, characters: 2000)

    /// The text in parts that the sheet draws under each other. A first message can have thousands of lines, and
    /// SwiftUI would draw them as one layer, tens of thousands of points high.
    var parts: [String] {
      var parts: [[Substring]] = []
      var characters = 0
      for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
        var rest = line
        repeat {
          let piece = rest.prefix(Self.maxPart.characters)
          rest = rest.dropFirst(piece.count)
          if let last = parts.last, last.count < Self.maxPart.lines,
            characters + piece.count <= Self.maxPart.characters
          {
            parts[parts.count - 1].append(piece)
            characters += piece.count
          } else {
            parts.append([piece])
            characters = piece.count
          }
        } while !rest.isEmpty
      }
      return parts.map { $0.joined(separator: "\n") }
    }
  }

  let id = UUID()
  let surface: ExtensionSurface
  let extensionID: String
  /// nil for an installed extension.
  let offer: ExtensionOffer?
  /// The bytes of a local file. nil for an extension of a marketplace and for an installed one.
  let file: Data?
  let permissions: ExtensionPermissions
  let title: String
  /// The title of the button that approves.
  let button: String
  /// Says why no permission has a mark, or nil when that needs no words.
  let note: String?
  /// What the extension says about itself.
  let about: [Row]
  /// What the extension may do and then where it comes from, with the changes marked.
  let rows: [Row]
  /// Whether the approval is on its way to sbd.
  var isSending = false
  /// sbd's refusal of the approval.
  var error: String?

  /// `installed` is the extension that the offer replaces, or nil for a new one.
  init(offer: ExtensionOffer, file: Data?, installed: ExtensionInfo?, surface: ExtensionSurface) {
    self.surface = surface
    extensionID = offer.id
    self.offer = offer
    self.file = file
    permissions = offer.permissions
    title = installed == nil ? "Install This Extension?" : "Update This Extension?"
    button = installed == nil ? "Approve and Install" : "Approve and Update"
    note =
      installed != nil && offer.approvedPermissions == nil
      ? "You haven't approved the installed version, so this is the whole list and not only what changes." : nil
    about = Self.about(name: offer.name, id: offer.id, version: offer.version, description: offer.description)
    rows =
      Self.rows(offer.permissions, offer.approvedPermissions) + Self.origin(offer.source, from: installed.map(\.source))
  }

  /// nil when sbd can't read the extension's manifest.
  init?(approving info: ExtensionInfo, surface: ExtensionSurface) {
    guard let permissions = info.permissions else { return nil }
    self.surface = surface
    extensionID = info.id
    offer = nil
    file = nil
    self.permissions = permissions
    title = "Approve This Extension?"
    button = "Approve"
    note = nil
    about = Self.about(name: info.name, id: info.id, version: info.version, description: info.description)
    rows = Self.rows(permissions, nil) + Self.origin(info.source, from: nil)
  }

  /// Two reviews of one extension with the same content ask the user the same question.
  var content: [String] { [offer?.sha256 ?? "", permissions.hash] + (about + rows).map(\.text) }

  /// The rows as the sheet draws them, one array for each section. The sections with a change come first. What the
  /// extension says about itself comes last, so its author can't fill the first screen with it.
  var sections: [[Row]] {
    let all = rows + about
    let starts = all.indices.filter { $0 == 0 || all[$0].section != all[$0 - 1].section }
    let sections = zip(starts, starts.dropFirst() + [all.count]).map { Array(all[$0..<$1]) }
    let isChanged = { (section: [Row]) in section.contains { $0.mark != .same } }
    return sections.filter(isChanged) + sections.filter { !isChanged($0) }
  }

  /// How many rows have a mark. nil when none has one, and when no permission could get one, because the count would
  /// then read as if the permissions stay the same.
  var changeText: String? {
    guard note == nil else { return nil }
    let count = rows.count { $0.mark != .same }
    return count == 0 ? nil : count == 1 ? "1 row changes. It comes first." : "\(count) rows change. They come first."
  }

  /// The word and the symbol that say what an update does with a row. nil for a row that stays.
  static func label(of mark: ExtensionPermissions.Change.Mark) -> (word: String, symbol: String)? {
    switch mark {
    case .same: nil
    case .added: ("Added", "plus.circle.fill")
    case .removed: ("Removed", "minus.circle.fill")
    }
  }

  private static func about(name: String, id: String, version: String, description: String) -> [Row] {
    [("name", name), ("id", id), ("version", version), ("description", description)]
      .filter { !$0.1.isEmpty }.map { Row(section: $0.0, text: $0.1) }
  }

  private static let localFile = "Local file"

  private static func values(_ source: ExtensionOrigin?) -> [(section: String, text: String)] {
    guard let source else { return [("comes from", localFile)] }
    return [
      ("publisher", source.publisher), ("marketplace", source.marketplace.text), ("repository", source.pin.repo),
      ("path", source.pin.path), ("commit", source.pin.commit),
    ]
  }

  /// `old` is nil without an installed extension. nil inside is one from a local file.
  private static func origin(_ new: ExtensionOrigin?, from old: ExtensionOrigin??) -> [Row] {
    let values = values(new)
    guard let old = old.map(Self.values) else { return values.map { Row(section: $0.section, text: $0.text) } }
    let titles = values.map(\.section) + old.map(\.section).filter { title in !values.contains { $0.section == title } }
    return titles.flatMap { title -> [Row] in
      let new = values.first { $0.section == title }?.text
      let old = old.first { $0.section == title }?.text
      if let new, new == old { return [Row(section: title, text: new)] }
      return [
        old.map { Row(section: title, text: $0, mark: .removed) },
        new.map { Row(section: title, text: $0, mark: .added) },
      ].compactMap { $0 }
    }
  }

  /// `old` is nil when there is no approved set to compare with, and then no row has a mark.
  private static func rows(_ new: ExtensionPermissions, _ old: ExtensionPermissions?) -> [Row] {
    var rows = new.changes(from: old ?? new).map { Row(section: $0.section, text: $0.text, mark: $0.mark) }
    let (reads, writes) = ("tools that read", "tools that write")
    if !rows.contains(where: { $0.section == writes }) {
      let place = rows.lastIndex { $0.section == reads }.map { $0 + 1 } ?? rows.endIndex
      rows.insert(Row(section: writes, text: "none"), at: place)
    }
    return rows
  }
}

extension View {
  /// Shows the approval sheets that `surface` asked for on this window.
  func extensionApprovalSheet(_ model: BoardModel, for surface: ExtensionSurface) -> some View {
    let review = model.extensions.review.flatMap { $0.surface == surface ? $0 : nil }
    return sheet(
      item: Binding(get: { review }, set: { if $0 == nil, let review { model.cancelExtensionReview(review) } })
    ) {
      // A new identity makes the next review start with nothing seen and at the top of its list.
      ExtensionApprovalSheet(review: $0).id($0.id).environmentObject(model)
    }
  }
}

/// Whether the end of a scrolling list has been in view.
struct ListEnd: Equatable {
  /// The list's height when its end was last in view.
  private var seenHeight: CGFloat?

  var isSeen: Bool { seenHeight != nil }

  /// `visible` is the part of the list that shows, in the list's own coordinates, whose y grows downward. A list that
  /// grows after its end was in view has a new end.
  mutating func update(visible: CGRect, height: CGFloat) {
    // A scroll view rounds its place to the screen's pixels.
    let tolerance: CGFloat = 1
    if height > 0, visible.height > 0, visible.maxY.isFinite, visible.maxY >= height - tolerance {
      seenHeight = height
    } else if let seen = seenHeight, height > seen + tolerance {
      seenHeight = nil
    }
  }
}

/// The rows scroll, and the title, the refusal, and the buttons stay in view. Each row's value draws in a
/// box of its own, so no line of a manifest can look like a title or a mark of the app. The id under the title needs no
/// box, because `ExtensionManifest.idProblem` allows only 64 lowercase letters, digits, dots, and hyphens.
struct ExtensionApprovalSheet: View {
  @EnvironmentObject var model: BoardModel
  let review: ExtensionReview
  /// The sheet can open while the user clicks or types something else, so Approve waits a second.
  @State private var canApprove = false
  @State private var end = ListEnd()

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.medium) {
      Text(review.title).font(.title2.bold())
      Text(verbatim: review.extensionID).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
        .help(Text(verbatim: review.extensionID))
      Text("The extension can do only what this list says. An update that wants anything else asks you again.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      // The list gives the count, the note, and a refusal their room. A higher sheet could push its buttons below the window.
      VStack(alignment: .leading, spacing: Spacing.medium) {
        if let changes = review.changeText { Text(changes).bold() }
        if let note = review.note { Text(note).fixedSize(horizontal: false, vertical: true) }
        ExtensionReviewList(sections: review.sections, end: $end)
        if let error = review.error {
          Label {
            Text(verbatim: error).lineLimit(4).textSelection(.enabled).help(Text(verbatim: error))
          } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
          }
          .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(height: 372)
      HStack {
        if review.isSending {
          ProgressView().controlSize(.small)
          Text("Closing this doesn't stop it.").secondaryCaption()
        } else if !model.extensions.waitingReviews.isEmpty {
          Text("Another extension waits for your answer after this one.").secondaryCaption()
        }
        Spacer()
        Button(review.isSending ? "Close" : "Cancel", role: .cancel) { model.cancelExtensionReview(review) }
          .keyboardShortcut(.cancelAction)
          .clickAnchor("ext-cancel")
        // Return doesn't press it, because the sheet can open while the user types.
        Button(review.button) { model.approveExtension(review) }
          .disabled(!canApprove || !end.isSeen || review.isSending)
          .clickAnchor("ext-approve")
      }
    }
    .padding(20)
    .frame(width: 560)
    .announcesRefusal(review.error)
    .task {
      try? await Task.sleep(for: .seconds(1))
      canApprove = true
    }
  }
}

/// The rows of a review, and under them a line that says whether more follows. The line is outside the scroll area, where
/// a manifest can't draw, and it always takes the same room, so Approve doesn't move under the pointer.
struct ExtensionReviewList: View {
  let sections: [[ExtensionReview.Row]]
  @Binding var end: ListEnd
  @State private var scroller = Scroller()

  private struct Extent: Equatable {
    var visible: CGRect
    var height: CGFloat
  }

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.small) {
      ScrollView {
        ExtensionReviewSections(sections: sections, anchor: "ext-sheet-row")
          .padding(.trailing, Spacing.small)
          .background(ScrollerView(scroller: scroller))
          .onGeometryChange(for: Extent.self) {
            Extent(visible: $0.bounds(of: .scrollView) ?? .zero, height: $0.size.height)
          } action: { extent in
            var new = end
            new.update(visible: extent.visible, height: extent.height)
            if new != end { end = new }
          }
      }
      .clickAnchor("ext-sheet")
      HStack {
        Label(
          end.isSeen ? "You have seen the end of the list." : "The list goes on. Scroll to its end to approve.",
          systemImage: end.isSeen ? "checkmark.circle" : "arrow.down.circle.fill"
        )
        .fontWeight(end.isSeen ? .regular : .bold)
        Spacer()
        Button("Show More", action: scroller.pageDown)
          .shortcut(.showMorePermissions)
          .help(AppShortcut.showMorePermissions.help("Scroll down one screen"))
          .disabled(end.isSeen)
          .clickAnchor("ext-more")
      }
    }
    .onChange(of: end.isSeen) {
      if end.isSeen { AccessibilityNotification.Announcement("You have seen the end of the list.").post() }
    }
  }

  /// Scrolls the list by a screen. SwiftUI can scroll only to a view, and one row can be higher than the list.
  @MainActor
  final class Scroller {
    fileprivate weak var view: NSView?

    func pageDown() {
      guard let scroll = view?.enclosingScrollView else { return }
      let clip = scroll.contentView
      var next = clip.bounds
      // The next screen repeats the last lines, so a line that the edge cut is whole there.
      next.origin.y += next.height - 40
      clip.scroll(to: clip.constrainBoundsRect(next).origin)
      scroll.reflectScrolledClipView(clip)
    }
  }

  private struct ScrollerView: NSViewRepresentable {
    let scroller: Scroller

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { scroller.view = view }
  }
}

/// The rows of a review. The click anchor of each is `anchor` and its place.
struct ExtensionReviewSections: View {
  let sections: [[ExtensionReview.Row]]
  let anchor: String

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.medium) {
      ForEach(sections.indices, id: \.self) { i in
        SectionView(rows: sections[i], anchor: anchor, firstPlace: sections[..<i].joined().count)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct SectionView: View {
  let rows: [ExtensionReview.Row]
  let anchor: String
  /// The place of the first row among all rows of the sheet.
  let firstPlace: Int

  var body: some View {
    HStack(alignment: .top, spacing: Spacing.small) {
      Text(verbatim: title).font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 110, alignment: .leading).padding(.top, 6)
      VStack(alignment: .leading, spacing: Spacing.xSmall) {
        ForEach(rows.indices, id: \.self) { i in
          RowView(row: rows[i]).clickAnchor("\(anchor)-\(firstPlace + i)")
        }
      }
    }
  }

  private var title: String { rows[0].section.prefix(1).uppercased() + rows[0].section.dropFirst() }
}

private struct RowView: View {
  let row: ExtensionReview.Row

  var body: some View {
    let label = ExtensionReview.label(of: row.mark)
    let color: Color = row.mark == .added ? .green : row.mark == .removed ? .red : .secondary
    HStack(alignment: .top, spacing: Spacing.small) {
      if let label {
        Label(label.word, systemImage: label.symbol).font(.caption.bold()).foregroundStyle(color)
          .frame(width: 80, alignment: .leading).padding(.top, 6)
      }
      VStack(alignment: .leading, spacing: Spacing.xSmall) {
        let parts = row.parts
        VStack(alignment: .leading, spacing: 0) {
          ForEach(parts.indices, id: \.self) { i in
            Text(verbatim: parts[i])
              .font(.callout.monospaced())
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .padding(6)
        .background(color.opacity(label == nil ? 0.08 : 0.12))
        // Stacked accents can draw outside the text's own frame.
        .clipShape(RoundedRectangle(cornerRadius: Radius.small))
        .overlay(RoundedRectangle(cornerRadius: Radius.small).stroke(color.opacity(0.35)))
        if row.isBlank { Text("This text is blank.").secondaryCaption() }
      }
    }
    .accessibilityElement(children: .combine)
  }
}
