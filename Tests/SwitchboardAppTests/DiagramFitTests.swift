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

  var diagram: HostedElement? { elements.first { $0.label.hasPrefix("Mermaid diagram: ") } }

  /// The buttons other than the one that copies the source.
  var otherButtons: [HostedElement] {
    elements.filter { $0.role == "AXButton" && $0.label != "Copy diagram source" }
  }

  /// Waits until the diagram shows and the content has its size.
  func settled() async {
    let end = ContinuousClock.now + .seconds(30)
    while diagram == nil, ContinuousClock.now < end { await step() }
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
    #expect(content.visible.insetBy(dx: -1, dy: -1).contains(frame))
    // A diagram that is cut off has another shape.
    #expect(abs(frame.width / frame.height / (natural.width / natural.height) - 1) < 0.1)
    #expect(content.contentSize.height - frame.height < 120)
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
