import AppKit
import SwiftUI
import Testing

@testable import SwitchboardApp

/// The left-to-right chart that the diagram popover cut off at its right edge.
private let wideChart = """
  flowchart LR
      Phil([Phil]) --> Chat[Project chat]
      Chat -->|spawn| Session[Session in its own worktree]
      Session --> Working{State}
      Working -->|has a question| NeedsYou[Needs you]
      NeedsYou -->|answered| Session
      Working -->|PR approved and green| Ready[Ready to merge]
      Ready -->|merged| Done[Done]
  """

/// A view in a window that is never shown. A real popover's animation stops the test process's run loop, and the
/// process then exits with status 0.
@MainActor
private final class ShownContent<Content: View> {
  private let controller: NSHostingController<Content>
  private let window: NSWindow
  private let size: NSSize?

  /// Without a `size`, the window takes the content's preferred size, as the terminal's diagram popover does.
  init(_ content: Content, size: NSSize? = nil) {
    HostedView.accessibilityOn
    self.size = size
    controller = NSHostingController(rootView: content)
    controller.sizingOptions = size == nil ? .preferredContentSize : []
    window = NSWindow(contentViewController: controller)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .aqua)
    update()
  }

  var contentSize: NSSize { controller.view.frame.size }

  /// The content's rectangle in the screen's coordinates, which accessibility frames use.
  var visible: NSRect { window.convertToScreen(controller.view.convert(controller.view.bounds, to: nil)) }

  private var elements: [HostedElement] { HostedView.elements(under: controller.view) }

  /// The drawn images. Each one's frame is the image's own, also where a scroll view clips it.
  var diagrams: [HostedElement] { elements.filter { $0.label.hasPrefix("Mermaid diagram: ") } }

  var diagram: HostedElement? { diagrams.first }

  /// The buttons other than the one that copies the source.
  var otherButtons: [HostedElement] {
    elements.filter { $0.role == "AXButton" && $0.label != "Copy diagram source" }
  }

  /// Waits until `count` diagrams show and the content has its size.
  func settled(diagrams count: Int = 1) async {
    let end = ContinuousClock.now + .seconds(30)
    while diagrams.count < count, ContinuousClock.now < end { await step() }
    for _ in 0..<10 { await step() }
  }

  private func step() async {
    update()
    try? await Task.sleep(for: .milliseconds(20))
  }

  /// SwiftUI starts a view's task once the view has drawn.
  private func update() {
    let view = controller.view
    view.layoutSubtreeIfNeeded()
    let wanted = size ?? controller.preferredContentSize
    if wanted.width > 0, wanted.height > 0, wanted != view.frame.size {
      window.setContentSize(wanted)
      view.layoutSubtreeIfNeeded()
    }
    if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
      view.cacheDisplay(in: view.bounds, to: bitmap)
    }
  }
}

@MainActor
@Suite(.timeLimit(.minutes(2))) struct DiagramFitTests {
  /// The natural size of the drawing, which `MermaidRenderer.shared` then holds. The renderer gives nil for a timeout,
  /// which a loaded machine can cause.
  private func render(_ source: String) async throws -> CGSize {
    var image: NSImage?
    for _ in 0..<5 where image == nil { image = await MermaidRenderer.shared.image(source, dark: false) }
    return try #require(image).size
  }

  private func popover(_ source: String) -> ShownContent<some View> {
    ShownContent(DiagramList(sources: [source]).environment(\.colorScheme, .light))
  }

  // MARK: - The size

  @Test(arguments: [
    // The width limits the first, and the height the second.
    (CGSize(width: 1500, height: 250), CGSize(width: 750, height: 125)),
    (CGSize(width: 400, height: 1000), CGSize(width: 200, height: 500)),
    // Each side is too long, and the height needs the smaller scale.
    (CGSize(width: 1500, height: 2000), CGSize(width: 375, height: 500)),
    // A diagram that fits keeps its size.
    (CGSize(width: 100, height: 40), CGSize(width: 100, height: 40)),
    (CGSize(width: 750, height: 500), CGSize(width: 750, height: 500)),
  ])
  func aDiagramShrinksToFitAndNeverGrows(natural: CGSize, expected: CGSize) {
    let size = DiagramFit.size(of: natural, in: CGSize(width: 750, height: 500))

    #expect(abs(size.width - expected.width) < 0.01)
    #expect(abs(size.height - expected.height) < 0.01)
  }

  // MARK: - The popover's content

  /// The popover can open before the render ends or after it.
  @Test(arguments: [wideChart, MermaidFixtures.removal], [true, false])
  func aLargeDiagramShowsWholeWithoutEmptySpaceBelow(chart: String, isDrawn: Bool) async throws {
    // The shared renderer keeps each drawing, so each case needs a source of its own.
    let source = chart + "\n%% \(isDrawn)"
    // The first render starts the web view, which can take longer than the renderer's timeout.
    _ = try await render(isDrawn ? source : "graph LR\n  Warm --> Up")

    let content = popover(source)
    await content.settled()

    let natural = try await render(source)
    let frame = try #require(content.diagram?.frame)
    // The frame is the image's, so an image that its scroll view cuts off reaches into the content's padding.
    #expect(content.visible.insetBy(dx: 15, dy: 15).contains(frame))
    #expect(abs(frame.width / frame.height / (natural.width / natural.height) - 1) < 0.1)
    #expect(content.contentSize.height - frame.height < 120)
  }

  // MARK: - Several diagrams

  private func list(_ sources: [String], maxSize: CGSize) -> ShownContent<some View> {
    ShownContent(
      DiagramList(sources: sources, renderer: .shared, maxSize: maxSize).environment(\.colorScheme, .light))
  }

  /// How much of the content's height the diagrams of `count` charts leave: the buttons above each, the space between
  /// them, and the padding.
  private func chrome(_ count: Int) -> CGFloat { CGFloat(count) * 28 + CGFloat(count - 1) * 16 + 32 }

  @Test(arguments: [2, 3])
  func aPopoverWithSeveralSmallDiagramsIsAsTallAsTheyAre(count: Int) async throws {
    let sources = (1...count).map { "graph LR\n  A\($0) --> B\($0)" }
    var heights: CGFloat = 0
    for source in sources { heights += try await render(source).height }
    let cap = CGSize(width: 1200, height: 700)

    let content = list(sources, maxSize: cap)
    await content.settled(diagrams: count)

    let frames = content.diagrams.compactMap(\.frame)
    try #require(frames.count == count)
    #expect(abs(content.contentSize.height - (heights + chrome(count))) < 8)
    #expect(content.contentSize.width < cap.width / 2)
    for frame in frames { #expect(content.visible.insetBy(dx: 15, dy: 15).contains(frame)) }
  }

  @Test func aPopoverWithMoreDiagramsThanFitStopsAtItsLargestSize() async throws {
    let sources = (1...3).map { "graph LR\n  C\($0) --> D\($0)" }
    var heights: CGFloat = 0
    for source in sources { heights += try await render(source).height }
    let cap = CGSize(width: 1200, height: (heights + chrome(3)) / 2)

    let content = list(sources, maxSize: cap)
    await content.settled(diagrams: 3)

    #expect(abs(content.contentSize.height - cap.height) < 1)
    let first = try #require(content.diagrams.first?.frame)
    #expect(content.visible.insetBy(dx: 15, dy: 0).contains(first))
  }

  /// A render that never ends stops the web process, so a long list must not render what the user doesn't scroll to.
  @Test func aLongListRendersOnlyTheDiagramsInView() async throws {
    let sources = (1...12).map { "graph LR\n  E\($0) --> F\($0)" }

    let content = list(sources, maxSize: CGSize(width: 600, height: 150))
    await content.settled()

    #expect(!content.diagrams.isEmpty)
    // The renderer draws one diagram at a time, so this one ends after each that the list asked for.
    _ = try await render("graph LR\n  E --> last")
    let drawn = sources.filter { MermaidRenderer.shared.cached($0, dark: false) != nil }
    #expect(!drawn.isEmpty)
    // The space holds two diagrams. A lazy stack also makes the next few.
    #expect(drawn.count < sources.count / 2)
    #expect(content.contentSize == CGSize(width: 600, height: 150))
  }

  @Test func eachOfSeveralLargeDiagramsShowsWhole() async throws {
    let sources = [wideChart + "\n%% first of two", wideChart + "\n%% second of two"]
    let natural = try await render(sources[0])
    _ = try await render(sources[1])
    let cap = CGSize(width: 760, height: 700)

    let content = list(sources, maxSize: cap)
    await content.settled(diagrams: 2)

    let frames = content.diagrams.compactMap(\.frame)
    try #require(frames.count == 2)
    for frame in frames {
      #expect(frame.minX >= content.visible.minX + 15 && frame.maxX <= content.visible.maxX - 15)
      #expect(abs(frame.width / frame.height / (natural.width / natural.height) - 1) < 0.1)
    }
  }

  @Test func aShrunkDiagramHasAButtonThatShowsItAtFullSize() async throws {
    let natural = try await render(wideChart)
    let content = popover(wideChart)
    await content.settled()
    let fitted = try #require(content.diagram?.frame)
    try #require(fitted.height < natural.height * 0.8)
    try #require(content.otherButtons.count == 1)

    content.otherButtons[0].press()
    await content.settled()

    let full = try #require(content.diagram?.frame)
    #expect(full.height >= natural.height - 1)
  }

  @Test func aDiagramThatFitsKeepsItsSizeAndHasNoSizeButton() async throws {
    let source = "graph LR\n  A --> B"
    let natural = try await render(source)
    let content = popover(source)
    await content.settled()

    let frame = try #require(content.diagram?.frame)
    #expect(abs(frame.height - natural.height) < 1)
    #expect(content.otherButtons.isEmpty)
  }

  /// A reply's Markdown shows a wide diagram at its natural size in a scroll view.
  @Test func aDiagramOutsideThePopoverKeepsItsNaturalSize() async throws {
    let natural = try await render(wideChart)
    let content = ShownContent(
      MermaidDiagramView(source: wideChart).environment(\.colorScheme, .light), size: NSSize(width: 400, height: 400))
    await content.settled()

    let frame = try #require(content.diagram?.frame)
    #expect(frame.height >= natural.height - 1)
    #expect(content.otherButtons.isEmpty)
  }
}
