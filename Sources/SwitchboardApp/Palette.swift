import AppKit
import SwiftUI
import SwitchboardCore

extension Color {
  /// A color that draws `light` or `dark`, each an sRGB hex value, in the matching appearance.
  fileprivate init(light: Int, dark: Int) {
    func color(_ hex: Int) -> NSColor {
      NSColor(
        srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
    let (light, dark) = (color(light), color(dark))
    self.init(
      nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
  }
}

/// The colors behind text.
enum Surface {
  /// The sidebar and the Inbox's list.
  static let list = Color(light: 0xeef0f4, dark: 0x141923)
  /// The session header and the Inbox's detail.
  static let detail = Color(light: 0xffffff, dark: 0x1b212c)
  /// A terminal pane.
  static let terminal = Color(light: 0xf7f8fa, dark: 0x12161e)
  /// A gray badge.
  static let chip = Color(light: 0xdfe3ea, dark: 0x262e3c)
  /// A divider between two parts of a surface.
  static let line = Color(light: 0xdfe3ea, dark: 0x2a3240)
  /// The selected row of a list. Of the `Ink` colors, only `primary` and `secondary` are readable on it.
  static let selection = Color(light: 0xd3dcec, dark: 0x2b3a55)
  /// A filled control or count, under `Ink.onAccent`.
  static let accent = Color(light: 0x35558c, dark: 0x8fb0e8)
}

/// The colors of text that carries no state.
enum Ink {
  static let primary = Color(light: 0x1a1e27, dark: 0xe9ecf2)
  static let secondary = Color(light: 0x50586a, dark: 0xadb5c4)
  static let tertiary = Color(light: 0x5f6778, dark: 0x929bad)
  static let onAccent = Color(light: 0xffffff, dark: 0x0e1522)
  /// Text on the system's emphasized selection color, which a selected Board card draws.
  static let onEmphasizedSelection = Color(nsColor: .alternateSelectedControlTextColor)
}

/// The colors of a problem. Yellow has no other use. Red also marks a PR with changes requested and a removed line.
struct ProblemTone {
  let text: Color
  let background: Color

  static let failed = ProblemTone(
    text: Color(light: 0xc02a21, dark: 0xff8f86), background: Color(light: 0xfde9e7, dark: 0x401f1f))
  static let warning = ProblemTone(
    text: Color(light: 0x806000, dark: 0xecc658), background: Color(light: 0xfbf1cf, dark: 0x383012))
}

/// The hues that the session states and the PR states share.
enum Hue {
  static let orange = Color(light: 0xff9f1c, dark: 0xff9f1c)
  /// Orange that is readable as text.
  static let orangeText = Color(light: 0x8a4b00, dark: 0xffbd66)
  static let green = Color(light: 0x15803d, dark: 0x5fd083)
  /// Green that is readable as text on `Surface.list` and on a green badge.
  static let greenText = Color(light: 0x11702f, dark: 0x5fd083)
  static let blue = Color(light: 0x1d5fc4, dark: 0x86b4ff)
  static let purple = Color(light: 0x7440c4, dark: 0xc3a1ff)
  static let gray = Ink.tertiary

  fileprivate static let orangeBackground = Color(light: 0xffefd6, dark: 0x3a2a12)
  fileprivate static let greenBackground = Color(light: 0xe1f4e7, dark: 0x17321f)
  fileprivate static let blueBackground = Color(light: 0xe4edfb, dark: 0x1a2d4d)
  fileprivate static let purpleBackground = Color(light: 0xefe8fb, dark: 0x30264a)
}

extension AttentionState {
  /// The color of the state's mark. Text in the state's color uses `badgeText`.
  var color: Color {
    switch self {
    case .needsYou: Hue.orange
    case .readyToMerge: Hue.green
    case .canContinue: Hue.blue
    case .working: Hue.purple
    case .readyForReview, .waiting, .done, .stale, .notStarted: Hue.gray
    }
  }

  var badgeText: Color {
    switch self {
    case .needsYou: Hue.orangeText
    case .readyToMerge: Hue.greenText
    case .canContinue, .working: color
    case .readyForReview, .waiting, .done, .stale, .notStarted: Ink.secondary
    }
  }

  var badgeBackground: Color {
    switch self {
    case .needsYou: Hue.orangeBackground
    case .readyToMerge: Hue.greenBackground
    case .canContinue: Hue.blueBackground
    case .working: Hue.purpleBackground
    case .readyForReview, .waiting, .done, .stale, .notStarted: Surface.chip
    }
  }
}

extension PRStatus {
  /// Review states are blue, not orange, because orange is the Needs you color.
  var color: Color {
    switch self {
    case .approved: Hue.greenText
    case .changesRequested: ProblemTone.failed.text
    case .reviewRequired, .notApproved: Hue.blue
    case .merged: Hue.purple
    case .draft, .closed: Hue.gray
    }
  }
}
