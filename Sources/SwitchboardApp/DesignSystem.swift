import SwiftUI
import SwitchboardCore

/// The values that views share so that the same element looks the same everywhere.
enum Design {
  /// The opacity of a tinted badge's background.
  static let badgeTint = 0.18
  /// The ring of a highlighted session. Accent is the selection and focus color, so the ring uses the attention color.
  static let highlight = AttentionState.needsYou.color
  static let highlightRingWidth: CGFloat = 2.5
  /// The leading and trailing inset of the text and controls in a list pane: its header row, its section headers, and
  /// its rows' content. The Board pads its lanes by the same amount, so every main view starts its content at one x.
  static let listInset = Spacing.large
}

/// The steps of the app's spacing grid, in points, for padding and stack spacing.
enum Spacing {
  static let xSmall: CGFloat = 4
  static let small: CGFloat = 8
  static let medium: CGFloat = 12
  static let large: CGFloat = 16
  static let xLarge: CGFloat = 24
}

/// The app's corner radii, in points.
enum Radius {
  /// A field, a code block, or another small inset box.
  static let small: CGFloat = 6
}

/// An icon-only borderless button on a card or a sidebar row. It draws in the secondary color.
struct CardIconButton: View {
  let systemImage: String
  let label: String
  let help: String
  var disabled = false
  let action: () -> Void

  var body: some View {
    Button(action: action) { Image(systemName: systemImage) }
      .buttonStyle(.borderless)
      .foregroundStyle(.secondary)
      .disabled(disabled)
      .accessibilityLabel(label)
      .help(help)
  }
}

/// How large a `pill` badge draws.
enum PillSize {
  /// Beside a name in a list, such as a chat's unread count.
  case small
  /// On its own in a card or a header, such as a session's state.
  case regular
}

/// The fonts of the text under or beside a view's main text.
enum CaptionStyle {
  case line, bold, monospaced, small, smallBold

  var font: Font {
    switch self {
    case .line: .caption
    case .bold: .caption.bold()
    case .monospaced: .caption.monospaced()
    case .small: .caption2
    case .smallBold: .caption2.bold()
    }
  }
}

extension View {
  func captionFont(_ style: CaptionStyle = .line) -> some View { font(style.font) }

  /// Caption-size text in the secondary color, for a line under or beside the main text.
  func secondaryCaption() -> some View {
    captionFont().foregroundStyle(.secondary)
  }

  /// A capsule badge in `color`. A tinted badge draws the color faintly behind text in the color, or behind primary
  /// text when `plainText` is true, because colored text on its own tint is hard to read in a sentence. A filled badge
  /// draws white text on the solid color, for a count that must stand out.
  func pill(_ color: Color, size: PillSize = .small, filled: Bool = false, plainText: Bool = false) -> some View {
    captionFont(size == .small ? .smallBold : .bold)
      .padding(.horizontal, size == .small ? 5 : 6)
      .padding(.vertical, size == .small ? 1 : 2)
      .background(Capsule().fill(filled ? color : color.opacity(Design.badgeTint)))
      .foregroundStyle(filled ? AnyShapeStyle(.white) : plainText ? AnyShapeStyle(.primary) : AnyShapeStyle(color))
  }
}
