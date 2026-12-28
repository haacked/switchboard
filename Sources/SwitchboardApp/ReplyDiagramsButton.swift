import SwiftUI
import SwitchboardCore

/// The content of a popover that draws the Mermaid diagrams `sources`.
struct DiagramList: View {
  let sources: [String]

  var body: some View {
    ScrollView([.vertical, .horizontal]) {
      LazyVStack(alignment: .leading, spacing: 16) {
        ForEach(sources, id: \.self) { MermaidDiagramView(source: $0) }
      }
      .padding()
    }
    .frame(minWidth: 320, idealWidth: 720, maxWidth: 1000, minHeight: 200, idealHeight: 560, maxHeight: 800)
  }
}

/// Opens the Mermaid diagrams of `texts` in a popover. The button hides when the texts have none. `kind` is the kind
/// of the session whose texts `BoardModel.diagramTexts(for:)` picks. It sets the button's help.
struct ReplyDiagramsButton: View {
  let texts: [String]
  let kind: SessionKind
  @State private var showing = false

  var body: some View {
    let sources = Self.diagramSources(texts)
    if !sources.isEmpty {
      Button(sources.count == 1 ? "Diagram" : "Diagrams (\(sources.count))") { showing = true }
        .help(Self.help(for: kind))
        .popover(isPresented: $showing, arrowEdge: .bottom) { DiagramList(sources: sources) }
    }
  }

  static func help(for kind: SessionKind) -> String {
    kind.isUserConversation
      ? "Show the Mermaid diagrams in this conversation" : "Show the Mermaid diagrams in the last reply"
  }

  /// The Mermaid diagrams of `texts`, in the order of the texts. The list leaves out a diagram that repeats an
  /// earlier one.
  static func diagramSources(_ texts: [String]) -> [String] {
    var seen = Set<String>()
    return texts.flatMap(sources).filter { seen.insert($0).inserted }
  }

  private final class Sources {
    let list: [String]
    init(_ list: [String]) { self.list = list }
  }

  /// SwiftUI asks for the body each time the model changes, so the diagrams of recent replies stay parsed.
  private static let cache: NSCache<NSString, Sources> = {
    let cache = NSCache<NSString, Sources>()
    // A conversation's texts include its chat log, which holds up to 50 messages.
    cache.countLimit = 128
    return cache
  }()

  private static func sources(_ text: String) -> [String] {
    if let found = cache.object(forKey: text as NSString) { return found.list }
    let list = MarkdownBlock.mermaidSources(text)
    cache.setObject(Sources(list), forKey: text as NSString)
    return list
  }
}
