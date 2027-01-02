import SwiftUI
import SwitchboardCore

/// The content of a popover that draws the Mermaid diagrams `sources`. Each diagram shrinks until all of it shows. The
/// popover takes the size of its diagrams, and several diagrams scroll once they are taller than `maxSize`.
struct DiagramList: View {
  let sources: [String]
  let renderer: MermaidRenderer
  let maxSize: CGSize

  private static let padding: CGFloat = 16

  @MainActor init(sources: [String]) {
    self.init(sources: sources, renderer: .shared, maxSize: Self.maxSize(on: NSScreen.main?.visibleFrame.size))
  }

  init(sources: [String], renderer: MermaidRenderer, maxSize: CGSize) {
    self.sources = sources
    self.renderer = renderer
    self.maxSize = maxSize
  }

  /// The most diagrams that a popover renders at once to take the size of its content.
  static let maximumEager = 3

  /// The largest popover on a screen, which leaves room for its arrow and the screen's edges.
  static func maxSize(on screen: CGSize?) -> CGSize {
    let screen = screen ?? CGSize(width: 1024, height: 768)
    return CGSize(width: min(1200, screen.width - 80), height: min(700, screen.height - 80))
  }

  var body: some View {
    if sources.count == 1 {
      diagram(sources[0]).padding(Self.padding)
    } else {
      let diagrams = ForEach(sources, id: \.self, content: diagram)
      if sources.count <= Self.maximumEager {
        ScrollView(.vertical) { VStack(alignment: .leading, spacing: 16) { diagrams }.padding(Self.padding) }
          .frame(maxHeight: maxSize.height)
          .fixedSize()
      } else {
        // A lazy stack renders only the diagrams that the user scrolls to. It has no size of its own before that.
        ScrollView(.vertical) { LazyVStack(alignment: .leading, spacing: 16) { diagrams }.padding(Self.padding) }
          .frame(width: maxSize.width, height: maxSize.height)
      }
    }
  }

  private func diagram(_ source: String) -> some View {
    FittedDiagramView(
      source: source, renderer: renderer,
      space: CGSize(width: maxSize.width - 2 * Self.padding, height: maxSize.height - 2 * Self.padding))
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
        .popover(isPresented: $showing, arrowEdge: .bottom) { DiagramList(sources: sources).popoverSurface() }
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
