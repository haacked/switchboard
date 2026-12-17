import SwiftUI
import SwitchboardCore

/// A Mermaid diagram that `MermaidRenderer` draws, at its natural size in a horizontal scroll view, with a button
/// that copies its source. The source shows as a code block while the render runs and when it fails. VoiceOver reads
/// the source as part of the diagram's label.
struct MermaidDiagramView: View {
  let source: String
  let renderer: MermaidRenderer
  @Environment(\.colorScheme) private var colorScheme
  @State private var rendered: NSImage?

  init(source: String, renderer: MermaidRenderer = .shared) {
    self.source = source
    self.renderer = renderer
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
    .task(id: MermaidRenderer.Key(source: source, dark: dark)) {
      rendered = nil
      let image = await renderer.image(source, dark: dark)
      // A task that SwiftUI cancelled for a newer source must not show its older diagram.
      if !Task.isCancelled { rendered = image }
    }
  }
}
