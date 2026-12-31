import SwiftUI
import SwitchboardCore

/// The values that views share so that the same element looks the same everywhere.
enum Design {
  /// The opacity of a tinted badge's background.
  static let badgeTint = 0.18
  /// The ring of a highlighted session. Accent is the focus color and orange means Needs you, so the ring uses the
  /// text color.
  static let highlight = Ink.primary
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

/// The app's type sizes, in points.
enum TypeScale: CaseIterable {
  /// The question on an Inbox card.
  case question
  /// The session's name in its header.
  case name
  /// The goal in a session's brief.
  case goal
  /// Summaries and the context of a decision.
  case summary
  /// Status, rows, and controls.
  case body
  /// Second lines, chips, and times.
  case secondary
  case sectionLabel

  var size: CGFloat {
    switch self {
    case .question: 20
    case .name: 17
    case .goal: 15
    case .summary: 14
    case .body: 13
    case .secondary: 12
    case .sectionLabel: 11
    }
  }

  var weight: Font.Weight {
    switch self {
    case .question, .name, .sectionLabel: .semibold
    case .goal: .medium
    case .summary, .body, .secondary: .regular
    }
  }

  var font: Font { .system(size: size, weight: weight) }
}

/// The fonts of the text under or beside a view's main text.
enum CaptionStyle {
  case line, bold, monospaced, small, smallBold
  /// The title above a section of a list or a card.
  case section

  /// The font in a view that `appSurface` covers.
  var scaledFont: Font {
    switch self {
    case .line, .small: TypeScale.secondary.font
    case .bold, .smallBold: TypeScale.secondary.font.weight(.semibold)
    case .monospaced: TypeScale.secondary.font.monospaced()
    case .section: TypeScale.sectionLabel.font
    }
  }

  /// The font in the other views.
  var systemFont: Font {
    switch self {
    case .line: .caption
    case .bold, .section: .caption.bold()
    case .monospaced: .caption.monospaced()
    case .small: .caption2
    case .smallBold: .caption2.bold()
    }
  }
}

extension EnvironmentValues {
  /// Whether captions use `TypeScale`. A view shared with the Board or a sheet keeps the system's caption fonts there.
  @Entry var usesTypeScale = false
}

private struct CaptionFont: ViewModifier {
  @Environment(\.usesTypeScale) private var scaled
  let style: CaptionStyle

  func body(content: Content) -> some View { content.font(scaled ? style.scaledFont : style.systemFont) }
}

/// Sets the font of a sidebar row's text in a view that `appSurface` covers. The app crashes when the list compares
/// two rows that hold the font themselves, so the row holds this modifier.
private struct BodyFont: ViewModifier {
  @Environment(\.usesTypeScale) private var scaled

  func body(content: Content) -> some View {
    if scaled { content.font(TypeScale.body.font) } else { content }
  }
}

extension View {
  /// Draws the view on `surface`, with its captions in `TypeScale` and its text in `Ink`.
  func appSurface(_ surface: Color) -> some View {
    background(surface)
      .backgroundStyle(surface)
      .environment(\.usesTypeScale, true)
      .foregroundStyle(Ink.primary, Ink.secondary, Ink.tertiary)
  }

  /// Draws text in the secondary color that `appSurface` sets. `Text` has a `foregroundStyle` of its own, whose
  /// `.secondary` is always the system's gray.
  func secondaryText() -> some View { foregroundStyle(.secondary) }

  /// `appSurface` sets the text color, which a link would otherwise take.
  func linkText() -> some View { foregroundStyle(Color(nsColor: .linkColor)) }

  func linkButton() -> some View { buttonStyle(.link).linkText() }

  /// Draws a divider in the surfaces' line color.
  func surfaceLine() -> some View { overlay(Surface.line) }

  func captionFont(_ style: CaptionStyle = .line) -> some View { modifier(CaptionFont(style: style)) }

  /// The background and the text colors of a selected sidebar row. The list's own selection uses the user's accent
  /// color, on which the state colors are not readable. This background covers it, so it is 1 pt wider. The list
  /// gives its rows a font whose size follows the system's sidebar size setting, so a row on an app surface sets the
  /// size of its text.
  func sidebarRowChrome(selected: Bool) -> some View {
    modifier(BodyFont())
      .foregroundStyle(Ink.primary, Ink.secondary, selected ? Ink.secondary : Ink.tertiary)
      .environment(\.backgroundProminence, selected ? .increased : .standard)
      .listRowBackground(
        RoundedRectangle(cornerRadius: Radius.small).fill(selected ? Surface.selection : .clear)
          .padding(.horizontal, 9))
  }

  /// The title above a section of a list or a card.
  func sectionLabel() -> some View { captionFont(.section).foregroundStyle(.secondary) }

  /// Caption-size text in the secondary color, for a line under or beside the main text.
  func secondaryCaption() -> some View {
    captionFont().foregroundStyle(.secondary)
  }

  /// A capsule badge in `color`. A tinted badge draws the color faintly behind text in the color, or behind primary
  /// text when `plainText` is true, because colored text on its own tint is hard to read in a sentence. A filled badge
  /// draws white text on the solid color, for a count that must stand out.
  func pill(_ color: Color, size: PillSize = .small, filled: Bool = false, plainText: Bool = false) -> some View {
    pill(
      text: filled ? AnyShapeStyle(.white) : plainText ? AnyShapeStyle(.primary) : AnyShapeStyle(color),
      background: filled ? color : color.opacity(Design.badgeTint), size: size)
  }

  /// A capsule badge in the colors of `state`.
  func pill(_ state: AttentionState, size: PillSize = .regular) -> some View {
    pill(text: state.badgeText, background: state.badgeBackground, size: size)
  }

  /// A gray capsule badge.
  func grayPill() -> some View { pill(text: Ink.secondary, background: Surface.chip) }

  func pill(text: some ShapeStyle, background: Color, size: PillSize = .small) -> some View {
    captionFont(size == .small ? .smallBold : .bold)
      .padding(.horizontal, size == .small ? 5 : 6)
      .padding(.vertical, size == .small ? 1 : 2)
      .background(Capsule().fill(background))
      .foregroundStyle(text)
  }
}
