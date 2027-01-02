import SwiftUI
import SwitchboardCore

/// The chip after the PR link in the session header of a PR that belongs to a stack. It shows the PR's place in the
/// stack, and a click opens `StackPopover` with the whole stack.
struct StackChip: View {
  let stack: PRStack
  @State private var showing = false

  /// The PR's place in its own chain and the number of PRs in the stack, such as "2 of 4".
  static func text(for stack: PRStack) -> String { "\(stack.position) of \(stack.count)" }

  /// One line per PR, top of the stack first, each "#N title" with the PR's state when it is not open.
  static func help(for stack: PRStack) -> String {
    stack.entries.indices.reversed().map { i in
      let entry = stack.entries[i]
      let state = entry.state == .open && !entry.draft ? nil : entry.stateName
      let notes = [state, i == stack.current ? "this PR" : nil].compactMap { $0 }
      let line = "#\(entry.number) \(entry.title)"
      return notes.isEmpty ? line : "\(line) (\(notes.joined(separator: ", ")))"
    }.joined(separator: "\n")
  }

  var body: some View {
    Button {
      showing = true
    } label: {
      HStack(spacing: 2) {
        Image(systemName: "square.stack")
        Text(Self.text(for: stack))
      }
    }
    .buttonStyle(.borderless)
    .foregroundStyle(.secondary)
    .accessibilityLabel("Stack of pull requests, \(Self.text(for: stack))")
    .help(Self.help(for: stack))
    .clickAnchor("stack-chip")
    .popover(isPresented: $showing, arrowEdge: .bottom) {
      StackPopover(stack: stack) { showing = false }
        .popoverSurface()
    }
  }
}

/// One row of `StackPopover`.
struct StackRow: Equatable, Identifiable {
  /// A session other than the current one that owns the row's PR.
  struct Owner: Equatable {
    var id: String
    var name: String
  }

  var number: Int
  var title: String
  var symbol: String
  /// The state that the glyph shows, for VoiceOver.
  var state: String
  /// The glyph's color, which the reference card's chip also gives a PR in that state.
  var tone: ReferenceCardContent.Tone
  var indent: Int
  /// Whether the row is the PR whose header opened the popover.
  var highlighted: Bool
  /// The PR on GitHub. The highlighted row has none.
  var link: URL?
  /// The other session that owns the row's PR. The highlighted row has none.
  var owner: Owner?

  var id: Int { number }

  /// The rows of `stack`, top of the stack first.
  static func rows(of stack: PRStack, names: SessionNames) -> [StackRow] {
    stack.entries.enumerated().reversed().map { i, entry in
      let current = i == stack.current
      return StackRow(
        number: entry.number, title: entry.title, symbol: symbol(of: entry), state: entry.stateName,
        tone: .pullRequest(entry.state, draft: entry.draft), indent: entry.depth, highlighted: current,
        link: current ? nil : URL(httpsOnly: entry.url),
        owner: current ? nil : entry.session.map { Owner(id: $0, name: names.name($0)) })
    }
  }

  private static func symbol(of entry: PRStack.Entry) -> String {
    switch entry.state {
    case .open: entry.draft ? "circle.dashed" : "arrow.triangle.pull"
    case .merged: "arrow.triangle.merge"
    case .closed: "xmark.circle"
    }
  }
}

/// The PRs of a stack, top first, with the branch that the bottom PR merges into under the last row.
struct StackPopover: View {
  let stack: PRStack
  let close: () -> Void
  @EnvironmentObject var model: BoardModel

  static func caption(for stack: PRStack) -> String { "Merges into \(stack.base)" }

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.xSmall) {
      ForEach(StackRow.rows(of: stack, names: model.sessionNames)) { row in
        HStack(spacing: Spacing.small) {
          label(row)
          if let owner = row.owner {
            let help = "Show session \(owner.name)"
            Button {
              close()
              model.selectUnlisted(owner.id)
            } label: {
              Image(systemName: "arrow.right.circle")
            }
            .buttonStyle(.borderless)
            .help(help)
            .accessibilityLabel(help)
            .clickAnchor("stack-row-\(row.number)-session")
          }
        }
        .padding(.leading, CGFloat(row.indent) * Spacing.medium)
        .padding(.horizontal, Spacing.xSmall)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          row.highlighted ? Surface.selection : .clear,
          in: RoundedRectangle(cornerRadius: Radius.small))
      }
      Text(Self.caption(for: stack)).secondaryCaption().padding(.horizontal, Spacing.xSmall)
    }
    .padding(Spacing.medium)
    .frame(width: 380)
    // The header's line of links sets the caption font, which the popover would inherit.
    .font(TypeScale.body.font)
  }

  private func label(_ row: StackRow) -> some View {
    HStack(spacing: Spacing.xSmall) {
      Image(systemName: row.symbol).foregroundStyle(row.tone.color).accessibilityLabel(row.state)
      if let url = row.link {
        PRLink(text: "#\(row.number) \(row.title)", url: url).lineLimit(1).truncationMode(.tail)
      } else {
        Text(verbatim: "#\(row.number) \(row.title)").lineLimit(1).truncationMode(.tail)
      }
    }
    .accessibilityAddTraits(row.highlighted ? .isSelected : [])
    .help(row.title)
    .clickAnchor("stack-row-\(row.number)")
  }
}
