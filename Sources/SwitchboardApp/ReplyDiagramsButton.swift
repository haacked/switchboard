import SwiftUI
import SwitchboardCore

/// Opens the Mermaid diagrams of the session's last reply in a popover. Hidden when the reply has none.
struct ReplyDiagramsButton: View {
  let reply: String
  @State private var showing = false

  var body: some View {
    let sources = Self.sources(reply)
    if !sources.isEmpty {
      Button(sources.count == 1 ? "Diagram" : "Diagrams (\(sources.count))") { showing = true }
        .help("Show the Mermaid diagrams in the last reply")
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

  private static func sources(_ reply: String) -> [String] {
    if let found = cache.object(forKey: reply as NSString) { return found.list }
    let list = MarkdownBlock.mermaidSources(reply)
    cache.setObject(Sources(list), forKey: reply as NSString)
    return list
  }
}
