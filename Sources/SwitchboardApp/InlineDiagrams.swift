import AppKit
import SwitchboardCore

/// Draws Mermaid diagrams in the Claude terminal over the rows that show their source. A diagram that would be too
/// small to read there doesn't show, and neither does one that Mermaid can't draw.
@MainActor
final class InlineDiagrams {
  /// A diagram's source and the space for its drawing, in the host's coordinates.
  struct Block {
    var source: String
    var frame: NSRect
  }

  enum State {
    case drawn
    /// The user asked for the source of a diagram that could be drawn.
    case showsSource
    /// The render is still running or failed, or the drawing would be too small.
    case undrawable
  }

  private enum Drawing {
    case running
    case done(NSImage?)
  }

  /// The smallest scale at which a diagram shows. Mermaid's text is 16 pt high at natural size, so it is at least 8 pt.
  static let minScale = 0.5
  /// The space around a drawing. The leading space is the margin that Claude Code leaves beside its text.
  private static let margin = NSSize(width: 14, height: 2)
  /// Finished drawings of diagrams that left the screen stay up to this count.
  private static let maxDrawings = 16

  /// Draws a source in the dark or light theme. Tests replace it.
  var draw: (String, Bool) async -> NSImage? = { await MermaidRenderer.shared.image($0, dark: $1) }
  /// How long after a failed render each new try comes. A timeout can pass. The renderer answers from its cache for a
  /// source that Mermaid rejects. A render that times out ends the web view's process, so one more try is the limit.
  var retryDelays: [Duration] = [.seconds(10)]
  /// Runs when a source has its image, or when its last try failed.
  var onDrawn: () -> Void = {}
  private(set) var views: [InlineDiagramView] = []

  private unowned let host: NSView
  /// The host's subview that the drawings go under.
  private let front: NSView
  /// Holds failures too. A render that hangs takes seconds and holds up all others, so it doesn't run again on each
  /// refresh.
  private var drawings: [MermaidRenderer.Key: Drawing] = [:]
  /// The scalars of each diagram whose source the user asked for. String equality calls two spellings of a letter
  /// equal, and Mermaid can draw them differently.
  private var sourceShown: Set<[Unicode.Scalar]> = []

  init(host: NSView, under front: NSView) {
    self.host = host
    self.front = front
  }

  /// Shows the drawings of `blocks` and removes all others.
  func show(_ blocks: [Block], theme: TerminalTheme) {
    let dark = theme.scheme == .dark
    if drawings.count > Self.maxDrawings { prune(keeping: blocks, dark: dark) }
    var shown: [(block: Block, image: NSImage, size: NSSize)] = []
    for block in blocks {
      request(MermaidRenderer.Key(source: block.source, dark: dark))
      guard let (image, size) = fit(block, dark: dark), !showsSource(block.source) else { continue }
      shown.append((block, image, size))
    }
    while views.count > shown.count { views.removeLast().removeFromSuperview() }
    while views.count < shown.count {
      let view = InlineDiagramView()
      host.addSubview(view, positioned: .below, relativeTo: front)
      views.append(view)
    }
    for (view, (block, image, size)) in zip(views, shown) {
      view.frame = block.frame
      view.show(
        image, source: block.source, background: theme.background,
        in: NSRect(
          x: Self.margin.width, y: block.frame.height - Self.margin.height - size.height, width: size.width,
          height: size.height))
    }
  }

  func hide() {
    views.forEach { $0.removeFromSuperview() }
    views = []
  }

  func state(of block: Block, dark: Bool) -> State {
    guard fit(block, dark: dark) != nil else { return .undrawable }
    return showsSource(block.source) ? .showsSource : .drawn
  }

  private func showsSource(_ source: String) -> Bool { sourceShown.contains(Array(source.unicodeScalars)) }

  /// Switches between a diagram's drawing and its source. The next `show` applies it.
  func toggleSource(_ source: String) {
    let scalars = Array(source.unicodeScalars)
    if sourceShown.remove(scalars) == nil { sourceShown.insert(scalars) }
  }

  /// The finished drawing of `block` and its size, or nil when it can't show.
  private func fit(_ block: Block, dark: Bool) -> (NSImage, NSSize)? {
    guard case .done(let image?) = drawings[MermaidRenderer.Key(source: block.source, dark: dark)] else { return nil }
    let space = block.frame.insetBy(dx: Self.margin.width, dy: Self.margin.height).size
    let size = DiagramFit.size(of: image.size, in: space)
    guard size.width >= image.size.width * Self.minScale, size.width > 0 else { return nil }
    return (image, size)
  }

  private func request(_ key: MermaidRenderer.Key) {
    guard drawings[key] == nil else { return }
    drawings[key] = .running
    Task { @MainActor [weak self, draw] in
      var image = await draw(key.source, key.dark)
      for delay in self?.retryDelays ?? [] where image == nil {
        try? await Task.sleep(for: delay)
        guard self != nil else { return }
        image = await draw(key.source, key.dark)
      }
      self?.drawings[key] = .done(image)
      self?.onDrawn()
    }
  }

  private func prune(keeping blocks: [Block], dark: Bool) {
    let keys = Set(blocks.map { MermaidRenderer.Key(source: $0.source, dark: dark) })
    drawings = drawings.filter { key, drawing in
      if case .running = drawing { return true }
      return keys.contains(key)
    }
  }
}

/// One drawing over the rows of its source. Mouse events pass to the terminal under it.
final class InlineDiagramView: NSView {
  private var image: NSImage?
  /// Where the image goes in the view.
  private var imageFrame = NSRect.zero
  private var background = NSColor.textBackgroundColor

  init() {
    super.init(frame: .zero)
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func show(_ image: NSImage, source: String, background: NSColor, in imageFrame: NSRect) {
    let same = self.image === image && self.imageFrame == imageFrame && self.background == background
    self.image = image
    self.background = background
    self.imageFrame = imageFrame
    guard !same else { return }
    needsDisplay = true
    setAccessibilityLabel(MermaidDiagramView.accessibilityLabel(source))
  }

  override var isOpaque: Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    background.setFill()
    bounds.fill()
    NSGraphicsContext.current?.imageInterpolation = .high
    image?.draw(in: imageFrame)
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
