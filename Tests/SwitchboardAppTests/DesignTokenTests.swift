import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

extension RGB {
  init(hex: Int) {
    self.init(
      red: Double(hex >> 16 & 0xff) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255)
  }

  /// The color that `color` draws in `mode`.
  init(_ color: SwiftUI.Color, in mode: Mode) {
    var resolved = RGB.black
    mode.appearance.performAsCurrentDrawingAppearance { resolved = RGB(NSColor(color)) }
    self = resolved
  }
}

struct TextPair: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let text: SwiftUI.Color
  let background: SwiftUI.Color

  init(_ name: String, _ text: SwiftUI.Color, on background: SwiftUI.Color) {
    testDescription = name
    self.text = text
    self.background = background
  }

  static let surfaces: [TextPair] = [
    ("shell", Surface.shell), ("list", Surface.list), ("detail", Surface.detail),
  ]
  .flatMap { name, surface in
    [
      TextPair("primary on \(name)", Ink.primary, on: surface),
      TextPair("secondary on \(name)", Ink.secondary, on: surface),
      TextPair("tertiary on \(name)", Ink.tertiary, on: surface),
    ]
  }

  static let chips = [
    TextPair("primary on chip", Ink.primary, on: Surface.chip),
    TextPair("secondary on chip", Ink.secondary, on: Surface.chip),
    TextPair("primary on selection", Ink.primary, on: Surface.selection),
    TextPair("secondary on selection", Ink.secondary, on: Surface.selection),
    TextPair("text on accent", Ink.onAccent, on: Surface.accent),
    TextPair("failed on detail", ProblemTone.failed.text, on: Surface.detail),
    TextPair("warning on detail", ProblemTone.warning.text, on: Surface.detail),
    TextPair("failed on shell", ProblemTone.failed.text, on: Surface.shell),
    TextPair("warning on shell", ProblemTone.warning.text, on: Surface.shell),
    TextPair("failed on list", ProblemTone.failed.text, on: Surface.list),
    TextPair("warning on list", ProblemTone.warning.text, on: Surface.list),
    TextPair("failed", ProblemTone.failed.text, on: ProblemTone.failed.background),
    TextPair("warning", ProblemTone.warning.text, on: ProblemTone.warning.background),
    TextPair("to-do count on shell", AttentionState.needsYou.badgeText, on: Surface.shell),
    TextPair("text on orange", Ink.onOrange, on: Hue.orange),
    TextPair("to-do count on list", AttentionState.needsYou.badgeText, on: Surface.list),
    TextPair("to-do count on selection", AttentionState.needsYou.badgeText, on: Surface.selection),
    TextPair("to-do count on detail", AttentionState.needsYou.badgeText, on: Surface.detail),
  ]

  static let badges = AttentionState.allCases.map {
    TextPair("\($0.title) badge", $0.badgeText, on: $0.badgeBackground)
  }

  static let all = surfaces + chips + badges
}

@Suite struct TextContrast {
  @Test(arguments: TextPair.all, Mode.allCases)
  func textIsReadableOnItsBackground(pair: TextPair, mode: Mode) {
    let background = RGB(pair.background, in: mode)
    let ratio = RGB(pair.text, in: mode).contrast(with: background)

    #expect(ratio >= 4.5, "\(pair.testDescription) in \(mode) has contrast \(ratio)")
  }

  // RGB blends a translucent color over black, so the ratios above hold only for opaque colors.
  @Test(arguments: TextPair.all, Mode.allCases)
  func bothColorsAreOpaque(pair: TextPair, mode: Mode) {
    mode.appearance.performAsCurrentDrawingAppearance {
      for color in [pair.text, pair.background] {
        #expect(NSColor(color).usingColorSpace(.sRGB)?.alphaComponent == 1)
      }
    }
  }
}

struct FillCase: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let pressed: Bool
  let lit: Bool
  let surface: SwiftUI.Color

  static let all: [FillCase] = [("list", Surface.list), ("detail", Surface.detail)].flatMap { name, surface in
    [
      FillCase(testDescription: "at rest on \(name)", pressed: false, lit: false, surface: surface),
      FillCase(testDescription: "under the pointer on \(name)", pressed: false, lit: true, surface: surface),
      FillCase(testDescription: "pressed on \(name)", pressed: true, lit: true, surface: surface),
    ]
  }
}

@Suite struct ProminentOptionFill {
  @Test(arguments: FillCase.all, Mode.allCases)
  func theLabelIsReadableOnTheFillInEachState(fill: FillCase, mode: Mode) {
    let opacity = OptionCardFill.prominentOpacity(pressed: fill.pressed, lit: fill.lit)
    let surface = RGB(fill.surface, in: mode)
    var drawn = RGB.black
    mode.appearance.performAsCurrentDrawingAppearance {
      drawn = RGB(NSColor(Surface.accent).withAlphaComponent(opacity), over: surface)
    }

    let ratio = RGB(Ink.onAccent, in: mode).contrast(with: drawn)

    #expect(ratio >= 4.5, "\(fill.testDescription) in \(mode) has contrast \(ratio)")
  }

  /// The color at the center of a box that holds no label.
  @MainActor private func drawn(pressed: Bool, on surface: SwiftUI.Color, in mode: Mode) throws -> RGB {
    let box = OptionCardChrome(prominent: true, pressed: pressed) { Color.clear.frame(width: 40, height: 20) }
    let host = NSHostingView(rootView: box.appSurface(surface))
    host.appearance = mode.appearance
    host.frame = NSRect(x: 0, y: 0, width: 80, height: 40)
    let bitmap = try #require(NSBitmapImageRep(data: host.picture()))
    return RGB(try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)), over: .black)
  }

  /// A test can't hold the pointer over the box, so this leaves that state out.
  @MainActor @Test(arguments: FillCase.all.filter { $0.pressed || !$0.lit }, Mode.allCases)
  func theLabelIsReadableOnTheBoxAsItDraws(fill: FillCase, mode: Mode) throws {
    let ratio = RGB(Ink.onAccent, in: mode).contrast(
      with: try drawn(pressed: fill.pressed, on: fill.surface, in: mode))

    #expect(ratio >= 4.5, "\(fill.testDescription) in \(mode) has contrast \(ratio)")
  }

  @MainActor @Test(arguments: Mode.allCases) func aPressChangesTheBox(mode: Mode) throws {
    let rest = try drawn(pressed: false, on: Surface.detail, in: mode)
    let pressed = try drawn(pressed: true, on: Surface.detail, in: mode)

    #expect(!rest.isClose(to: pressed))
  }

  @Test func eachStateDrawsADifferentFill() {
    let rest = OptionCardFill.prominentOpacity(pressed: false, lit: false)
    let hover = OptionCardFill.prominentOpacity(pressed: false, lit: true)
    let pressed = OptionCardFill.prominentOpacity(pressed: true, lit: true)

    #expect(rest > hover && hover > pressed)
  }
}

@MainActor
@Suite struct CaptionFonts {
  /// The list of a sidebar gives its rows an 11, 13, or 15 pt font, which the system's sidebar size setting picks.
  @Test(arguments: [11, 13, 15] as [CGFloat], [false, true])
  func aSidebarRowOnAnAppSurfaceDrawsItsTextAtTheBodySize(listSize: CGFloat, selected: Bool) {
    let name = Text("Rate limits for the public API").fontWeight(.medium)
    let row = name.sidebarRowChrome(selected: selected).font(.system(size: listSize)).appSurface(Surface.list)

    #expect(idealWidth(row) == idealWidth(name.font(TypeScale.body.font)))
  }

  /// A group chat lists its conversations in the same rows, outside an app surface.
  @Test(arguments: [11, 13, 15] as [CGFloat], [false, true])
  func aSidebarRowElsewhereKeepsTheListsFont(listSize: CGFloat, selected: Bool) {
    let name = Text("Rate limits for the public API").fontWeight(.medium)
    let row = name.sidebarRowChrome(selected: selected).font(.system(size: listSize))

    #expect(idealWidth(row) == idealWidth(name.font(.system(size: listSize))))
  }

  @Test func onlyAnAppSurfaceUsesTheTypeScale() {
    let text = Text("Waiting for a review")

    #expect(idealWidth(text.captionFont()) == idealWidth(text.font(.caption)))
    #expect(idealWidth(text.captionFont().appSurface(Surface.list)) == idealWidth(text.font(TypeScale.secondary.font)))
  }
}

@Suite struct TypeScaleSteps {
  // The switch has no default, so a new step fails to build until it gets a size here.
  func expected(_ step: TypeScale) -> CGFloat {
    switch step {
    case .question: 20
    case .name: 17
    case .goal: 15
    case .summary: 14
    case .body: 13
    case .secondary: 12
    case .sectionLabel: 11
    }
  }

  @Test(arguments: TypeScale.allCases)
  func hasItsSize(step: TypeScale) {
    #expect(step.size == expected(step))
  }

  @Test(arguments: [
    (TypeScale.question, Font.Weight.semibold), (.name, .semibold), (.goal, .medium), (.sectionLabel, .semibold),
  ])
  func hasItsWeight(step: TypeScale, weight: Font.Weight) {
    #expect(step.weight == weight)
  }
}
