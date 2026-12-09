import SwiftUI
import SwitchboardCore

/// A Mermaid diagram that `MermaidRenderer` draws, at its natural size in a horizontal scroll view, with a button
/// that copies its source. The source shows as a code block while the render runs and when it fails.
struct MermaidDiagramView: View {
  let source: String
  @Environment(\.colorScheme) private var colorScheme
  @State private var rendered: NSImage?

  var body: some View {
    let dark = colorScheme == .dark
    let image = rendered ?? MermaidRenderer.shared.cached(source, dark: dark)
    Group {
      if let image {
        // The diagram has no text to select, so the button is the only way to copy its source.
        HStack(alignment: .top, spacing: 8) {
          ScrollView(.horizontal) { Image(nsImage: image) }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Mermaid diagram")
          DraftCopyButton.diagram(source)
        }
      } else {
        MarkdownCodeBlock(text: source)
      }
    }
    .task(id: "\(dark) \(source)") {
      rendered = nil
      rendered = await MermaidRenderer.shared.image(source, dark: dark)
    }
  }
}
