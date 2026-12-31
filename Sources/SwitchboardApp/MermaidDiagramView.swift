import SwiftUI
import SwitchboardCore

/// A Mermaid diagram that `MermaidRenderer` draws, at its natural size in a horizontal scroll view, with a button
/// that copies its source. The source shows as a code block while the render runs and when it fails.
struct MermaidDiagramView: View, Equatable {
  let source: String
  let renderer: MermaidRenderer

  @MainActor init(source: String) {
    self.init(source: source, renderer: .shared)
  }

  init(source: String, renderer: MermaidRenderer) {
    self.source = source
    self.renderer = renderer
  }

  /// SwiftUI compares a `String` input with string equality and skips `body` when it finds no change. Two spellings
  /// of a letter that Mermaid draws differently would then show the first one's diagram.
  nonisolated static func == (a: Self, b: Self) -> Bool {
    a.renderer === b.renderer && MermaidRenderer.sameScalars(a.source, b.source)
  }

  nonisolated static func accessibilityLabel(_ source: String) -> String { "Mermaid diagram: \(source)" }

  var body: some View {
    RenderedDiagram(source: source, renderer: renderer) { image in
      HStack(alignment: .top, spacing: 8) {
        if let image {
          ScrollView(.horizontal) { Image(nsImage: image) }
            .frame(maxWidth: .infinity, alignment: .leading)
            .diagramAccessibility(source)
        } else {
          MarkdownCodeBlock(text: source)
        }
        DraftCopyButton.diagram(source)
      }
    }
  }
}

/// A Mermaid diagram that shrinks until all of it fits in `space`. A button above a shrunk one switches to its natural
/// size with scrolling. The view takes the size of its content.
struct FittedDiagramView: View, Equatable {
  let source: String
  let renderer: MermaidRenderer
  let space: CGSize
  @State private var isFullSize = false

  /// The height of the buttons above the diagram and the space under them.
  private static let buttonRowHeight: CGFloat = 28
  /// Keeps the popover of a small diagram from getting too narrow.
  private static let minWidth: CGFloat = 288
  /// The width of the source text, which shows while no drawing does.
  private static let sourceWidth: CGFloat = 688

  /// `MermaidDiagramView` compares its source the same way.
  nonisolated static func == (a: Self, b: Self) -> Bool {
    a.renderer === b.renderer && a.space == b.space && MermaidRenderer.sameScalars(a.source, b.source)
  }

  var body: some View {
    RenderedDiagram(source: source, renderer: renderer) { image in
      let room = CGSize(width: space.width, height: space.height - Self.buttonRowHeight)
      let fit = image.map { DiagramFit.size(of: $0.size, in: room) }
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 4) {
          Spacer(minLength: 0)
          if let image, image.size != fit {
            Button(isFullSize ? "Fit" : "Full Size") { isFullSize.toggle() }
              .buttonStyle(.borderless).controlSize(.small)
              .help(isFullSize ? "Shrink the diagram to fit" : "Show the diagram at its full size")
          }
          DraftCopyButton.diagram(source)
        }
        .frame(height: Self.buttonRowHeight, alignment: .top)
        if let image, let fit {
          let size = isFullSize ? image.size : fit
          ScrollView([.horizontal, .vertical]) {
            // The label is on the image, so its accessibility frame is the drawing's and not the scroll view's.
            Image(nsImage: image).resizable().frame(width: size.width, height: size.height)
              .diagramAccessibility(source)
          }
          .scrollDisabled(!isFullSize)
          .frame(width: min(size.width, room.width), height: min(size.height, room.height))
        } else {
          ScrollView(.vertical) { MarkdownCodeBlock(text: source) }
            .frame(width: min(Self.sourceWidth, room.width))
            .frame(maxHeight: room.height)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(minWidth: Self.minWidth, alignment: .leading)
      .fixedSize(horizontal: true, vertical: false)
    }
  }
}

/// The size a diagram gets in a space.
enum DiagramFit {
  /// `natural` scaled down to fit in `available`. It never scales up.
  static func size(of natural: CGSize, in available: CGSize) -> CGSize {
    guard natural.width > 0, natural.height > 0 else { return .zero }
    let scale = max(0, min(1, available.width / natural.width, available.height / natural.height))
    return CGSize(width: natural.width * scale, height: natural.height * scale)
  }
}

/// Renders `source` in the view's appearance and gives `content` the image, or nil while the render runs and when it
/// fails. A drawn diagram has no text to select, and the terminal's popover cannot select text, so `content` needs a
/// button that copies the source in either case.
private struct RenderedDiagram<Content: View>: View {
  let source: String
  let renderer: MermaidRenderer
  @ViewBuilder let content: (NSImage?) -> Content
  @Environment(\.colorScheme) private var colorScheme
  @State private var rendered: NSImage?

  var body: some View {
    let dark = colorScheme == .dark
    content(rendered ?? renderer.cached(source, dark: dark))
      // The children compare the source with string equality, so a new identity makes them take a new spelling.
      .id(Array(source.unicodeScalars))
      .task(id: Request(key: MermaidRenderer.Key(source: source, dark: dark), renderer: ObjectIdentifier(renderer))) {
        rendered = nil
        let image = await renderer.image(source, dark: dark)
        // A task that SwiftUI cancelled for a newer source must not show its older diagram.
        if !Task.isCancelled { rendered = image }
      }
  }
}

/// A new source, appearance, or renderer starts a new render.
private struct Request: Equatable {
  let key: MermaidRenderer.Key
  let renderer: ObjectIdentifier
}

extension View {
  /// VoiceOver reads the source as the diagram's label.
  fileprivate func diagramAccessibility(_ source: String) -> some View {
    accessibilityElement(children: .ignore).accessibilityLabel(MermaidDiagramView.accessibilityLabel(source))
  }
}
