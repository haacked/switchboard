import SwiftUI
import SwitchboardCore

/// A Mermaid diagram that `MermaidRenderer` draws, at its natural size in a horizontal scroll view, with a button
/// that copies its source. The source shows as a code block while the render runs and when it fails. VoiceOver reads
/// the source as part of the diagram's label.
struct MermaidDiagramView: View, Equatable {
  let source: String
  let renderer: MermaidRenderer
  @Environment(\.colorScheme) private var colorScheme
  @State private var rendered: NSImage?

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

  var body: some View {
    let dark = colorScheme == .dark
    let image = rendered ?? renderer.cached(source, dark: dark)
    // A drawn diagram has no text to select, and the terminal's popover cannot select text, so the button copies
    // the source in either case.
    HStack(alignment: .top, spacing: 8) {
      if let image {
        ScrollView(.horizontal) { Image(nsImage: image) }
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("Mermaid diagram: \(source)")
      } else {
        MarkdownCodeBlock(text: source)
      }
      DraftCopyButton.diagram(source)
    }
    // The children compare the source with string equality, so a new identity makes them take a new spelling.
    .id(Array(source.unicodeScalars))
    .task(id: Request(key: MermaidRenderer.Key(source: source, dark: dark), renderer: ObjectIdentifier(renderer))) {
      rendered = nil
      let image = await renderer.image(source, dark: dark)
      // A task that SwiftUI cancelled for a newer source must not show its older diagram.
      if !Task.isCancelled { rendered = image }
    }
  }

  /// A new source, appearance, or renderer starts a new render.
  private struct Request: Equatable {
    let key: MermaidRenderer.Key
    let renderer: ObjectIdentifier
  }
}
