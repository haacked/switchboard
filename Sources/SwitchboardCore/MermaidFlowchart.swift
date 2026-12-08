import Foundation

/// A Mermaid flowchart in the subset of Mermaid's `flowchart` and `graph` syntax that Switchboard draws.
/// `parse` returns nil for any statement outside the subset, so the caller shows the source instead of a
/// diagram with missing parts.
public struct MermaidFlowchart: Equatable, Sendable {
  public enum Direction: Equatable, Sendable { case topDown, bottomUp, leftRight, rightLeft }

  public enum Shape: Equatable, Sendable {
    case rectangle, rounded, stadium, subroutine, cylinder, circle, diamond, hexagon
  }

  public enum Line: Equatable, Sendable { case solid, dotted, thick }

  /// An sRGB color with components from 0 to 1.
  public struct Color: Equatable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
      self.red = red
      self.green = green
      self.blue = blue
    }

    /// A color written as `0xrrggbb`.
    public init(hex: UInt32) {
      self.init(
        red: Double(hex >> 16 & 0xff) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
  }

  /// The colors that `classDef` sets. Nil leaves the theme's color.
  public struct Style: Equatable, Sendable {
    public var fill: Color?
    public var stroke: Color?
    public var text: Color?

    public init(fill: Color? = nil, stroke: Color? = nil, text: Color? = nil) {
      self.fill = fill
      self.stroke = stroke
      self.text = text
    }
  }

  public struct Node: Equatable, Sendable {
    public var id: String
    /// The label's lines, joined by `\n`.
    public var label: String
    public var shape: Shape
    public var style: Style
  }

  public struct Edge: Equatable, Sendable {
    /// Indexes into `nodes`.
    public var from: Int
    public var to: Int
    /// The label's lines, joined by `\n`, or nil.
    public var label: String?
    public var line: Line
    public var arrowAtStart: Bool
    public var arrowAtEnd: Bool
  }

  public var direction: Direction
  public var nodes: [Node]
  public var edges: [Edge]

  /// The fence language of a Mermaid code block.
  public static let language = "mermaid"

  /// A chart with more nodes or edges than these is not drawn. The layout runs while SwiftUI draws the view.
  static let maxNodes = 100
  static let maxEdges = 200
  /// A longer line is not drawn. The edge regex takes time that grows faster than the line's length.
  static let maxLineLength = 1_000

  /// The flowchart that `source` describes, or nil when `source` holds anything outside the subset.
  public static func parse(_ source: String) -> MermaidFlowchart? {
    var parser = Parser()
    var header = true
    for line in source.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
      let line = line.trimmingCharacters(in: .whitespaces)
      if line.isEmpty || line.hasPrefix("%%") { continue }
      guard let found = statements(line) else { return nil }
      for statement in found {
        if header {
          guard let direction = direction(header: String(statement)) else { return nil }
          parser.direction = direction
          header = false
        } else if !parser.read(statement) {
          return nil
        }
        if parser.nodes.count > maxNodes { return nil }
      }
    }
    return parser.finish()
  }

  /// Whether each statement of `line` reads on its own as a flowchart statement, such as an edge or a
  /// `classDef`.
  static func isStatement(_ line: some StringProtocol) -> Bool {
    var parser = Parser()
    guard let found = statements(line.trimmingCharacters(in: .whitespaces)), !found.isEmpty else { return false }
    return found.allSatisfy { parser.read($0) }
  }

  /// Whether `line` starts with a `flowchart` or `graph` header, the first statement of a flowchart. The
  /// header may share its line with other statements after a `;`, as `parse` reads it.
  public static func isHeader(_ line: some StringProtocol) -> Bool {
    let first = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
    return direction(header: first.trimmingCharacters(in: .whitespaces)) != nil
  }

  /// The direction that a `flowchart` or `graph` header names. A header with no direction draws top down.
  private static func direction(header: String) -> Direction? {
    let words = header.split(whereSeparator: \.isWhitespace)
    guard let keyword = words.first, keyword == "flowchart" || keyword == "graph", words.count <= 2 else {
      return nil
    }
    switch words.dropFirst().first {
    case nil, "TB", "TD": return .topDown
    case "BT": return .bottomUp
    case "LR": return .leftRight
    case "RL": return .rightLeft
    default: return nil
    }
  }

  /// The statements of a line, which `;` separates outside brackets, quotes, edge labels, and entities. Nil
  /// when the line is longer than `maxLineLength`.
  private static func statements(_ line: String) -> [Substring]? {
    guard line.utf8.count <= maxLineLength else { return nil }
    let line = line.replacingOccurrences(of: entity, with: "$1\u{0}", options: .regularExpression)
    var found: [Substring] = []
    var depth = 0
    var quoted = false
    var piped = false
    var start = line.startIndex
    for index in line.indices {
      switch line[index] {
      case "\"": quoted.toggle()
      case "|" where !quoted: piped.toggle()
      case "[", "(", "{": if !quoted && !piped { depth += 1 }
      case "]", ")", "}": if !quoted && !piped { depth -= 1 }
      case ";" where depth == 0 && !quoted && !piped:
        found.append(line[start..<index])
        start = line.index(after: index)
      default: break
      }
    }
    found.append(line[start...])
    return found.map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\u{0}", with: ";")[...] }
      .filter { !$0.isEmpty }
  }

  /// An entity that `text` decodes, without its `;`. The pattern skips a numeric code such as `#35;`, because
  /// it reads the same as a color such as `#000;` at the end of a `classDef`.
  private static let entity = "([&#](" + entities.map(\.0).joined(separator: "|") + "));"

  private struct Parser {
    var direction = Direction.topDown
    var nodes: [Node] = []
    var index: [String: Int] = [:]
    var classes: [[String]] = []
    var classDefs: [String: Style] = [:]
    var edges: [Edge] = []

    mutating func read(_ statement: Substring) -> Bool {
      let words = statement.split(maxSplits: 1, whereSeparator: \.isWhitespace)
      switch words.first {
      case "classDef":
        guard words.count == 2 else { return false }
        return classDef(words[1])
      case "class":
        guard words.count == 2 else { return false }
        return assign(words[1])
      case "subgraph", "end", "style", "linkStyle", "click", "direction", "call", "href":
        return false
      default:
        return chain(statement)
      }
    }

    /// `classDef a,b fill:#fff,stroke:#000,color:#000`. A property it does not draw, or a color it cannot read,
    /// leaves the theme's color.
    mutating func classDef(_ rest: Substring) -> Bool {
      let parts = rest.split(maxSplits: 1, whereSeparator: \.isWhitespace)
      guard parts.count == 2 else { return false }
      var style = Style()
      for property in parts[1].split(separator: ",") {
        let pair = property.split(separator: ":", maxSplits: 1)
        guard pair.count == 2 else { continue }
        let color = MermaidFlowchart.color(pair[1].trimmingCharacters(in: .whitespaces))
        switch pair[0].trimmingCharacters(in: .whitespaces) {
        case "fill": style.fill = color
        case "stroke": style.stroke = color
        case "color": style.text = color
        default: break
        }
      }
      for name in parts[0].split(separator: ",") { classDefs[String(name)] = style }
      return true
    }

    /// `class a,b name`.
    mutating func assign(_ rest: Substring) -> Bool {
      let parts = rest.split(whereSeparator: \.isWhitespace)
      guard parts.count == 2 else { return false }
      for id in parts[0].split(separator: ",") {
        guard let node = index[String(id)] else { return false }
        classes[node].append(String(parts[1]))
      }
      return true
    }

    /// Node groups joined by edges, such as `A & B --> C -- label --> D`.
    mutating func chain(_ statement: Substring) -> Bool {
      var rest = statement
      guard var left = group(&rest) else { return false }
      while true {
        MermaidFlowchart.skipBlanks(&rest)
        if rest.isEmpty { return true }
        guard var edge = MermaidFlowchart.link(&rest) else { return false }
        MermaidFlowchart.skipBlanks(&rest)
        // The cap applies before the loop, because one wide `&` statement can name millions of edges.
        guard let right = group(&rest), edges.count + left.count * right.count <= MermaidFlowchart.maxEdges
        else { return false }
        for from in left {
          for to in right {
            (edge.from, edge.to) = (from, to)
            edges.append(edge)
          }
        }
        left = right
      }
    }

    /// Nodes joined by `&`.
    mutating func group(_ rest: inout Substring) -> [Int]? {
      var found: [Int] = []
      while true {
        guard let node = node(&rest) else { return nil }
        found.append(node)
        var after = rest
        MermaidFlowchart.skipBlanks(&after)
        guard after.first == "&" else { return found }
        rest = after.dropFirst()
        MermaidFlowchart.skipBlanks(&rest)
      }
    }

    /// A node's ID, then its shape and label, then `:::class`. A later mention that gives a shape replaces the
    /// earlier shape and label, as Mermaid does.
    mutating func node(_ rest: inout Substring) -> Int? {
      let id = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
      guard !id.isEmpty else { return nil }
      rest = rest.dropFirst(id.count)
      var shaped: (label: String, shape: Shape)?
      if MermaidFlowchart.unsupportedOpeners.contains(where: { rest.hasPrefix($0) }) { return nil }
      if let opener = MermaidFlowchart.openers.first(where: { rest.hasPrefix($0.open) }) {
        rest = rest.dropFirst(opener.open.count)
        guard let label = MermaidFlowchart.label(&rest, closer: opener.close) else { return nil }
        shaped = (label, opener.shape)
      }
      var nodeClasses: [String] = []
      if rest.hasPrefix(":::") {
        let name = rest.dropFirst(3).prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        guard !name.isEmpty else { return nil }
        nodeClasses.append(String(name))
        rest = rest.dropFirst(3 + name.count)
      }
      let key = String(id)
      let found: Int
      if let existing = index[key] {
        found = existing
        if let shaped {
          nodes[found].label = shaped.label
          nodes[found].shape = shaped.shape
        }
      } else {
        found = nodes.count
        index[key] = found
        nodes.append(Node(id: key, label: shaped?.label ?? key, shape: shaped?.shape ?? .rectangle, style: Style()))
        classes.append([])
      }
      classes[found] += nodeClasses
      return found
    }

    /// The chart with each node's style taken from the `default` class and then its own classes, in order. A
    /// class that no `classDef` defines changes nothing.
    func finish() -> MermaidFlowchart? {
      guard !nodes.isEmpty else { return nil }
      var styled = nodes
      for i in styled.indices {
        for name in ["default"] + classes[i] {
          guard let style = classDefs[name] else { continue }
          styled[i].style.fill = style.fill ?? styled[i].style.fill
          styled[i].style.stroke = style.stroke ?? styled[i].style.stroke
          styled[i].style.text = style.text ?? styled[i].style.text
        }
      }
      return MermaidFlowchart(direction: direction, nodes: styled, edges: edges)
    }
  }

  /// Longer openers come first, so `[(` wins over `[`.
  private static let openers: [(open: String, close: String, shape: Shape)] = [
    ("[(", ")]", .cylinder), ("([", "])", .stadium), ("[[", "]]", .subroutine), ("((", "))", .circle),
    ("{{", "}}", .hexagon), ("[", "]", .rectangle), ("(", ")", .rounded), ("{", "}", .diamond),
  ]

  /// The openers of the shapes the subset leaves out: `>asym]`, `[/lean/]`, `[\lean\]`, and the trapezoids.
  private static let unsupportedOpeners = [">", "[/", "[\\"]

  /// Reads a node label up to `closer`. A label in double quotes may hold the closer.
  private static func label(_ rest: inout Substring, closer: String) -> String? {
    var raw: Substring
    if rest.first == "\"" {
      guard let end = rest.dropFirst().firstIndex(of: "\"") else { return nil }
      raw = rest[rest.index(after: rest.startIndex)..<end]
      rest = rest[rest.index(after: end)...]
      guard rest.hasPrefix(closer) else { return nil }
    } else {
      guard let end = rest.range(of: closer) else { return nil }
      raw = rest[..<end.lowerBound]
      rest = rest[end.lowerBound...]
    }
    rest = rest.dropFirst(closer.count)
    return text(raw)
  }

  private static func skipBlanks(_ rest: inout Substring) { rest = rest.drop { $0 == " " || $0 == "\t" } }

  // The arrow forms: `-->`, `---`, `==>`, `===`, `-.->`, `-.-`, each with an optional `<` at the start.
  private static let arrow = #"(-{2,}>|-{3,}|={2,}>|={3,}|-\.+->|-\.+-)"#
  /// `A -->|label| B` or `A --> B`.
  private static let pipeLink = try! Regex(#"(<)?"# + arrow + #"(?:[ \t]*\|([^|]*)\|)?"#)
  /// `A -- label --> B`. The opener is `--`, `==`, or `-.`, and the closer is an arrow without its start.
  /// `text` trims the label, so the pattern has no blank runs around it to backtrack through.
  private static let textLink = try! Regex(#"(<)?(--|==|-\.)(.+?)(-{2,}>|-{3,}|={2,}>|={3,}|\.+->|\.+-)"#)

  /// The edge that `rest` starts with, from node 0 to node 0. The caller sets its ends.
  private static func link(_ rest: inout Substring) -> Edge? {
    if let match = try? pipeLink.prefixMatch(in: rest) {
      let token = match.output[2].substring ?? ""
      rest = rest[match.range.upperBound...]
      return Edge(
        from: 0, to: 0, label: match.output[3].substring.map(text).flatMap { $0.isEmpty ? nil : $0 },
        line: line(token), arrowAtStart: match.output[1].substring != nil, arrowAtEnd: token.hasSuffix(">"))
    }
    if let match = try? textLink.prefixMatch(in: rest) {
      let open = match.output[2].substring ?? ""
      let close = match.output[4].substring ?? ""
      rest = rest[match.range.upperBound...]
      return Edge(
        from: 0, to: 0, label: match.output[3].substring.map(text), line: line(open + close),
        arrowAtStart: match.output[1].substring != nil, arrowAtEnd: close.hasSuffix(">"))
    }
    return nil
  }

  private static func line(_ token: some StringProtocol) -> Line {
    token.contains("=") ? .thick : token.contains(".") ? .dotted : .solid
  }

  /// A label's text: without enclosing quotes, with `<br>` as a line break, and with HTML entities and
  /// Mermaid's `#name;` codes decoded.
  static func text(_ raw: Substring) -> String {
    var text = raw.trimmingCharacters(in: .whitespaces)
    if text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") { text = String(text.dropFirst().dropLast()) }
    text = text.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
    for (code, character) in entities {
      text = text.replacingOccurrences(of: "&\(code);", with: character)
      text = text.replacingOccurrences(of: "#\(code);", with: character)
    }
    return text.split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .joined(separator: "\n")
  }

  /// `amp` comes last, so `&amp;lt;` decodes to `&lt;` and not to `<`.
  private static let entities = [("quot", "\""), ("lt", "<"), ("gt", ">"), ("#39", "'"), ("apos", "'"), ("amp", "&")]

  /// A color written as `#rgb` or `#rrggbb`, or nil.
  static func color(_ text: String) -> Color? {
    guard text.hasPrefix("#") else { return nil }
    var hex = String(text.dropFirst())
    if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
    guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
    return Color(hex: value)
  }
}
