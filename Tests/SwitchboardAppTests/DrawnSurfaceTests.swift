import AppKit
import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

/// A view as it draws in a window that is never shown.
private struct Drawing {
  /// Solid glyphs, so most of the pixels of a text hold its color and not an antialiased edge.
  static let blocks = String(repeating: "\u{2588}", count: 10)
  /// A text that takes a line, as `blocks` does, and leaves most of the pixels behind it bare.
  static let dots = String(repeating: ".", count: 10)

  /// sRGB pixels from the top left. Their bytes are red, green, blue, and an unused one.
  private let pixels: [UInt32]
  private let width: Int
  private let scale: CGFloat
  let size: CGSize

  /// Draws `view` at `size`, or at its own size for nil. A view that leaves out its background draws magenta there.
  @MainActor init(_ view: some View, size: CGSize? = nil, in mode: Mode) throws {
    _ = NSApplication.shared
    let host = NSHostingView(rootView: view.background(Color(red: 1, green: 0, blue: 1)))
    let size = size ?? host.fittingSize
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = mode.appearance
    window.contentView = host
    defer { window.close() }
    let image = try #require(NSBitmapImageRep(data: host.picture())?.cgImage)
    let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))

    var pixels = [UInt32](repeating: 0, count: image.width * image.height)
    try pixels.withUnsafeMutableBytes { buffer in
      let context = try #require(
        CGContext(
          data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
          bytesPerRow: image.width * 4, space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    self.pixels = pixels
    self.size = size
    width = image.width
    scale = CGFloat(image.width) / size.width
  }

  /// The color at `x` and `y` points from the top left.
  func color(x: CGFloat, y: CGFloat) -> RGB { Self.color(pixels[Int(y * scale) * width + Int(x * scale)]) }

  private static func color(_ pixel: UInt32) -> RGB { RGB(hex: Int(UInt32(bigEndian: pixel) >> 8)) }

  /// The color of a text and the color behind it. `view` gets the text to draw.
  @MainActor static func text<V: View>(size: CGSize, in mode: Mode, _ view: (String) -> V) throws
    -> (ink: RGB, background: RGB)
  {
    let solid = try Drawing(view(blocks), size: size, in: mode).pixels
    let bare = try Drawing(view(dots), size: size, in: mode).pixels
    try #require(solid.count == bare.count)
    let changed = solid.indices.filter { solid[$0] != bare[$0] }

    let ink = try #require(mostCommon(changed.map { solid[$0] }), "the view did not draw the text")
    let background = try #require(mostCommon(changed.filter { solid[$0] == ink }.map { bare[$0] }))
    return (color(ink), color(background))
  }

  private static func mostCommon(_ pixels: [UInt32]) -> UInt32? {
    Dictionary(pixels.map { ($0, 1) }, uniquingKeysWith: +).max { $0.value < $1.value }?.key
  }
}

extension RGB {
  /// Whether the color is `token`. The screen's color space rounds a drawn color by a few steps of 255.
  fileprivate func isDrawn(from token: Color, in mode: Mode) -> Bool {
    isClose(to: RGB(token, in: mode), tolerance: 3.0 / 255)
  }
}

private enum CardText: String, CaseIterable, CustomTestStringConvertible {
  case name, line, moveBack, mergeError

  func card(_ text: String, paused: Bool) -> SessionSummary {
    var s = needsItem("s1", state: .waiting)
    if self == .name { s.name = text }
    s.reason = self == .line ? text : "Waits"
    s.board = BoardPlacement(
      column: .inProgress, since: 0,
      back: self == .moveBack ? BoardMove(from: .approved, reason: text, at: 0) : nil)
    if self == .mergeError { s.mergeError = text }
    if paused { s.pause = Pause(by: .you, since: 0) }
    return s
  }
}

private enum CardLook: String, CaseIterable, CustomTestStringConvertible {
  case plain, paused, selected, pausedAndSelected

  var paused: Bool { self == .paused || self == .pausedAndSelected }
  var selected: Bool { self == .selected || self == .pausedAndSelected }
}

@MainActor
@Suite struct BoardCardReadability {
  private func drawn(_ part: CardText, _ look: CardLook, in mode: Mode) throws -> (ink: RGB, background: RGB) {
    try Drawing.text(size: CGSize(width: 320, height: 200), in: mode) { text in
      let s = part.card(text, paused: look.paused)
      let model = appliedModel([s])
      if look.selected { model.setMultiSelection([s.id]) }
      return BoardCard(session: s).environmentObject(model)
        .frame(maxHeight: .infinity, alignment: .top)
        .detailSheet()
    }
  }

  @Test(arguments: CardLook.allCases, Mode.allCases)
  private func eachTextDrawsReadableInTheColorsOfItsLook(look: CardLook, mode: Mode) throws {
    for part in CardText.allCases {
      let (ink, background) = try drawn(part, look, in: mode)
      let ratio = ink.contrast(with: background)

      #expect(ratio >= 4.5, "\(part.rawValue) on a \(look.rawValue) card in \(mode) has contrast \(ratio)")
      if look.paused, part == .name || part == .line {
        #expect(ink.isDrawn(from: Ink.secondary, in: mode), "\(ink)")
      }
      if look.selected { #expect(background.isDrawn(from: Surface.selection, in: mode), "\(background)") }
    }
  }
}

private enum IssueLook: String, CaseIterable, CustomTestStringConvertible {
  case mine, workedOn, backlog

  static let focused = issue(1, "Focused", .mine)

  static func issue(_ number: Int, _ title: String, _ bucket: IssueBucket, backlog: Bool = false) -> ListedIssue {
    ListedIssue(
      issue: InboxIssue(
        repo: "acme/ledger", number: number, title: title, url: "https://github.com/acme/ledger/issues/\(number)",
        createdAt: "2026-11-01T10:00:00Z", updatedAt: "2026-11-10T10:00:00Z"),
      bucket: bucket, session: bucket == .workedOn ? "s1" : nil, backlog: backlog)
  }

  func row(_ title: String) -> ListedIssue {
    Self.issue(2, title, self == .workedOn ? .workedOn : .mine, backlog: self == .backlog)
  }
}

@MainActor
@Suite struct IssueListReadability {
  private static let size = CGSize(width: 640, height: 300)

  /// The Issues view as it draws beside the rail. The first issue is the selected one, and `row` is not selected.
  private func issues(_ row: ListedIssue) -> some View {
    let model = orgFilterModel()
    model.issueList = IssueList(
      viewer: "robin-k", issues: [IssueLook.focused, row], sources: [IssueSource(name: "acme/ledger")],
      team: IssueTeam(), presets: IssuePreset.defaults, branchPrefix: "robin/")
    model.issueScope = .all
    model.collapsedIssueSections = []
    model.issueFocus = IssueLook.focused.id
    return IssuesView().environmentObject(model).detailSheet()
  }

  @Test(arguments: IssueLook.allCases, Mode.allCases)
  private func aTitleDrawsInAnInkOnTheListsSurface(look: IssueLook, mode: Mode) throws {
    let (ink, background) = try Drawing.text(size: Self.size, in: mode) { issues(look.row($0)) }

    #expect(ink.isDrawn(from: look == .mine ? Ink.primary : Ink.secondary, in: mode), "\(ink)")
    #expect(background.isDrawn(from: Surface.list, in: mode), "\(background)")
  }

  @Test(arguments: Mode.allCases)
  func theListAndTheDetailDrawTheirOwnSurfaces(mode: Mode) throws {
    let drawing = try Drawing(issues(IssueLook.mine.row("Other")), size: Self.size, in: mode)
    let bottom = Self.size.height - 20

    #expect(drawing.color(x: 20, y: bottom).isDrawn(from: Surface.list, in: mode))
    #expect(drawing.color(x: Self.size.width - 20, y: bottom).isDrawn(from: Surface.detail, in: mode))
  }
}

private enum Floating: String, CaseIterable, CustomTestStringConvertible {
  case popover, sheet, hoverCard, slashCommands

  @MainActor @ViewBuilder var view: some View {
    switch self {
    case .popover: NotesPopover(session: needsItem("s1")).popoverSurface().environmentObject(offlineModel())
    case .sheet: Text("A sheet").padding().sheetContent(offlineModel())
    case .hoverCard: Text("A session").hoverCardFrame()
    case .slashCommands:
      SlashCompletionList(rows: SlashCommand.builtIns, highlighted: nil, accept: { _ in })
        .frame(width: 300, height: 120)
    }
  }
}

/// A point of Settings ▸ Extensions, which lays out its list 20 pt from the pane's edges and 190 pt wide.
private enum ExtensionPanePoint: String, CaseIterable, CustomTestStringConvertible {
  case margin, selectedRow, belowTheRows

  var point: CGPoint {
    switch self {
    case .margin: CGPoint(x: 8, y: 200)
    case .selectedRow: CGPoint(x: 204, y: 34)
    case .belowTheRows: CGPoint(x: 115, y: 300)
    }
  }
}

@MainActor
@Suite struct DrawnSurfaces {
  @Test(arguments: Floating.allCases, Mode.allCases)
  private func aFloatingViewDrawsTheDetailsSurface(_ floating: Floating, mode: Mode) throws {
    let drawing = try Drawing(floating.view, in: mode)
    let edge = drawing.color(x: 5, y: drawing.size.height / 2)

    #expect(edge.isDrawn(from: Surface.detail, in: mode), "\(edge)")
  }

  @Test(arguments: Mode.allCases)
  func aPopoversSurfaceReachesPastItsContent(mode: Mode) throws {
    let drawing = try Drawing(Floating.popover.view.padding(Spacing.xLarge), in: mode)
    let margin = drawing.color(x: Spacing.xLarge / 2, y: drawing.size.height / 2)

    #expect(margin.isDrawn(from: Surface.detail, in: mode), "\(margin)")
  }

  @Test(arguments: Mode.allCases)
  func theSelfDrivingListAndItsDetailDrawTheirOwnSurfaces(mode: Mode) throws {
    let size = CGSize(width: 640, height: 300)
    let view = SelfDrivingView().environmentObject(selfDrivingModel()).detailSheet()
    let drawing = try Drawing(view, size: size, in: mode)
    let bottom = size.height - 20

    #expect(drawing.color(x: 20, y: bottom).isDrawn(from: Surface.list, in: mode))
    #expect(drawing.color(x: size.width - 20, y: bottom).isDrawn(from: Surface.detail, in: mode))
  }

  @Test(arguments: Mode.allCases)
  func theLoopsListAndItsDetailDrawTheirOwnSurfaces(mode: Mode) throws {
    var session = needsItem("s1")
    session.schedules = [scheduleFixture("r1", next: nowMs() + 60 * minuteMs)]
    let model = appliedModel([session])
    let size = CGSize(width: 800, height: 700)
    let drawing = try Drawing(LoopsView().environmentObject(model).detailSheet(), size: size, in: mode)
    // Below the only loop, and above Background Activity.
    let y = size.height * 0.4

    #expect(drawing.color(x: 6, y: y).isDrawn(from: Surface.list, in: mode))
    #expect(drawing.color(x: size.width - 20, y: y).isDrawn(from: Surface.detail, in: mode))
  }

  @Test(arguments: Mode.allCases)
  func aDisabledLinkDrawsFainter(mode: Mode) throws {
    func contrast(disabled: Bool) throws -> Double {
      let (ink, background) = try Drawing.text(size: CGSize(width: 320, height: 60), in: mode) {
        Button($0) {}.linkButton().disabled(disabled).detailSheet()
      }
      return ink.contrast(with: background)
    }

    #expect(try contrast(disabled: true) < contrast(disabled: false))
  }

  /// The selection of a bordered list, as Settings ▸ Extensions has, reaches the list's edges.
  @Test(arguments: Mode.allCases)
  func aSelectedRowOfABorderedListCoversTheListsOwnSelection(mode: Mode) throws {
    let list = List(selection: .constant("a" as String?)) {
      Text("Tickets").sidebarRowChrome(selected: true, reachesEdges: true).tag("a")
    }
    .listStyle(.bordered)
    let size = CGSize(width: 200, height: 120)
    let drawing = try Drawing(list, size: size, in: mode)

    for x in [3, size.width - 3] {
      let edge = drawing.color(x: x, y: 12)
      #expect(edge.isDrawn(from: Surface.selection, in: mode), "\(x): \(edge)")
    }
  }

  @Test(arguments: Mode.allCases)
  func textBesideTheRailDrawsInTheInkOfTheDetailsSurface(mode: Mode) throws {
    let (ink, background) = try Drawing.text(size: CGSize(width: 320, height: 120), in: mode) {
      Text($0).secondaryText().detailSheet()
    }

    #expect(ink.isDrawn(from: Ink.secondary, in: mode), "\(ink)")
    #expect(background.isDrawn(from: Surface.detail, in: mode), "\(background)")
  }

  @Test(arguments: ExtensionPanePoint.allCases, Mode.allCases)
  private func theExtensionsPaneDrawsTheListsSurfaceAroundItsSelectedRow(_ place: ExtensionPanePoint, mode: Mode)
    throws
  {
    let model = offlineModel()
    model.extensions.listed = [SampleExtension.info()]
    model.extensionInSettings = SampleExtension.id
    let pane = ExtensionSettingsView().environmentObject(model).appSurface(Surface.list)
    let color = try Drawing(pane, in: mode).color(x: place.point.x, y: place.point.y)

    #expect(color.isDrawn(from: place == .selectedRow ? Surface.selection : Surface.list, in: mode), "\(color)")
  }

  @Test(arguments: Mode.allCases)
  func theMarginOfASettingsFormDrawsTheListsSurface(mode: Mode) throws {
    let form = SettingsForm { Section { Text("Live cap") } }
    let drawing = try Drawing(form, in: mode)
    let margin = drawing.color(x: 8, y: drawing.size.height / 2)

    #expect(margin.isDrawn(from: Surface.list, in: mode), "\(margin)")
  }
}
