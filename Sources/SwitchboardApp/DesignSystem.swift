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

/// An icon-only borderless button on a card or a list row. It draws in the secondary color.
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
  /// The title of a popover, a small dialog, a card, or an empty list.
  case heading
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
    case .heading, .body: 13
    case .secondary: 12
    case .sectionLabel: 11
    }
  }

  var weight: Font.Weight {
    switch self {
    case .question, .name, .heading, .sectionLabel: .semibold
    case .goal: .medium
    case .summary, .body, .secondary: .regular
    }
  }

  var font: Font { .system(size: size, weight: weight) }
}

/// The fonts of the text under or beside a view's main text.
enum CaptionStyle {
  case line, bold, monospaced
  /// The title above a section of a list or a card.
  case section

  var font: Font {
    switch self {
    case .line: TypeScale.secondary.font
    case .bold: TypeScale.secondary.font.weight(.semibold)
    case .monospaced: TypeScale.secondary.font.monospaced()
    case .section: TypeScale.sectionLabel.font
    }
  }
}

/// A link button that looks disabled while it is. `linkText` alone keeps the link color then.
private struct LinkButton: ViewModifier {
  @Environment(\.isEnabled) private var isEnabled

  func body(content: Content) -> some View {
    content.buttonStyle(.link).linkText().opacity(isEnabled ? 1 : 0.5)
  }
}

private struct CaptionFont: ViewModifier {
  let style: CaptionStyle

  func body(content: Content) -> some View { content.font(style.font) }
}

/// Sets the font of a list row's text. The app crashes when the list compares two rows that hold the font themselves,
/// so the row holds this modifier.
private struct BodyFont: ViewModifier {
  func body(content: Content) -> some View { content.font(TypeScale.body.font) }
}

extension View {
  /// Draws the view on `surface`, with its text in `Ink`.
  func appSurface(_ surface: Color) -> some View {
    background(surface)
      .backgroundStyle(surface)
      .surfaceInk()
  }

  /// Draws text in the colors that are readable on each `Surface`.
  func surfaceInk() -> some View { foregroundStyle(Ink.primary, Ink.secondary, Ink.tertiary) }

  /// A box with rounded corners and a border, on the detail's surface. The border takes no clicks.
  func borderedSurface(cornerRadius: CGFloat) -> some View {
    appSurface(Surface.detail)
      .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
      .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(Surface.line).allowsHitTesting(false))
  }

  /// A raised box over other content. With `passesClicks`, clicks on the box itself reach the content under it.
  func floatingSurface(cornerRadius: CGFloat, passesClicks: Bool = false) -> some View {
    surfaceInk()
      .background {
        RoundedRectangle(cornerRadius: cornerRadius).fill(Surface.detail).stroke(Surface.line).shadow(radius: 4)
          .allowsHitTesting(!passesClicks)
      }
  }

  /// Draws a popover's content on the detail's surface. The surface reaches past the content, so it also fills the
  /// popover's arrow.
  func popoverSurface() -> some View {
    appSurface(Surface.detail).background(Surface.detail.padding(-Spacing.xLarge))
  }

  /// Draws text in the secondary color that `appSurface` sets. `Text` has a `foregroundStyle` of its own, whose
  /// `.secondary` is always the system's gray.
  func secondaryText() -> some View { foregroundStyle(.secondary) }

  /// `appSurface` sets the text color, which a link would otherwise take.
  func linkText() -> some View { foregroundStyle(Color(nsColor: .linkColor)) }

  func linkButton() -> some View { modifier(LinkButton()) }

  /// Draws a divider in the surfaces' line color.
  func surfaceLine() -> some View { overlay(Surface.line) }

  func captionFont(_ style: CaptionStyle = .line) -> some View { modifier(CaptionFont(style: style)) }

  /// The background and the text colors of a selected list row. The list's own selection uses the user's accent
  /// color, on which the state colors are not readable. This background covers it, so it is 1 pt wider. The list
  /// gives its rows a font whose size follows the system's sidebar size setting, so a row sets the size of its text.
  /// With `reachesEdges`, the background fills the row, as the selection of a bordered list does.
  func sidebarRowChrome(selected: Bool, reachesEdges: Bool = false) -> some View {
    modifier(BodyFont())
      .foregroundStyle(Ink.primary, Ink.secondary, selected ? Ink.secondary : Ink.tertiary)
      .environment(\.backgroundProminence, selected ? .increased : .standard)
      .listRowBackground(
        RoundedRectangle(cornerRadius: reachesEdges ? 0 : Radius.small).fill(selected ? Surface.selection : .clear)
          .padding(.horizontal, reachesEdges ? 0 : 9))
  }

  /// The title above a section of a list or a card.
  func sectionLabel() -> some View { captionFont(.section).secondaryText() }

  /// Caption-size text in the secondary color, for a line under or beside the main text.
  func secondaryCaption() -> some View {
    captionFont().secondaryText()
  }

  /// Caption-size text that says what failed.
  func failedCaption() -> some View { captionFont().foregroundStyle(ProblemTone.failed.text) }

  /// The font, the least height, and the border of an editor for a prompt or a command.
  func monospacedEditor(minHeight: CGFloat) -> some View {
    font(TypeScale.body.font.monospaced())
      .frame(minHeight: minHeight)
      .editorBorder()
  }

  func editorBorder() -> some View { overlay(RoundedRectangle(cornerRadius: 4).stroke(Surface.line)) }

  /// A capsule badge on a tint of `color`. The text is primary, because colored text on its own tint is hard to read.
  func pill(_ color: Color, size: PillSize = .small) -> some View {
    pill(text: .primary, background: color.opacity(Design.badgeTint), size: size)
  }

  /// A capsule badge in the colors of `state`.
  func pill(_ state: AttentionState, size: PillSize = .regular) -> some View {
    pill(text: state.badgeText, background: state.badgeBackground, size: size)
  }

  /// A gray capsule badge.
  func grayPill() -> some View { pill(text: Ink.secondary, background: Surface.chip) }

  func pill(text: some ShapeStyle, background: Color, size: PillSize = .small) -> some View {
    captionFont(.bold)
      .padding(.horizontal, size == .small ? 5 : 6)
      .padding(.vertical, size == .small ? 1 : 2)
      .background(Capsule().fill(background))
      .foregroundStyle(text)
  }
}
