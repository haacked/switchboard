import SwiftUI
import SwitchboardCore

/// Opens the Mermaid diagrams of `texts` in a popover. Hidden when the texts have none.
struct ReplyDiagramsButton: View {
  let texts: [String]
  let help: String
  @State private var showing = false

  var body: some View {
    let sources = Self.diagramSources(texts)
    if !sources.isEmpty {
      Button(sources.count == 1 ? "Diagram" : "Diagrams (\(sources.count))") { showing = true }
        .help(help)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
          ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 16) {
              ForEach(Array(sources.enumerated()), id: \.offset) { MermaidDiagramView(source: $1) }
            }
            .padding()
          }
          .frame(minWidth: 320, idealWidth: 720, maxWidth: 1000, minHeight: 200, idealHeight: 560, maxHeight: 800)
        }
    }
  }

  /// The Mermaid diagrams of `texts`, in the order of the texts.
  static func diagramSources(_ texts: [String]) -> [String] {
    texts.flatMap(sources)
  }

  private final class Sources {
    let list: [String]
    init(_ list: [String]) { self.list = list }
  }

  /// SwiftUI asks for the body each time the model changes, so the diagrams of recent replies stay parsed.
  private static let cache: NSCache<NSString, Sources> = {
    let cache = NSCache<NSString, Sources>()
    cache.countLimit = 32
    return cache
  }()

  private static func sources(_ text: String) -> [String] {
    if let found = cache.object(forKey: text as NSString) { return found.list }
    let list = MarkdownBlock.mermaidSources(text)
    cache.setObject(Sources(list), forKey: text as NSString)
    return list
  }
}
