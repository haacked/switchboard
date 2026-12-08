import AppKit
import SwiftUI
import SwitchboardCore

/// A Mermaid flowchart with its layout, ready to draw.
struct MermaidDiagram {
  let chart: MermaidFlowchart
  let layout: MermaidLayout
  /// The diagram as text for VoiceOver: each edge in the direction of its arrow, with its label.
  let spokenDescription: String

  init(chart: MermaidFlowchart, layout: MermaidLayout) {
    self.chart = chart
    self.layout = layout
    func name(_ node: Int) -> String { chart.nodes[node].label.replacingOccurrences(of: "\n", with: " ") }
    let edges = chart.edges.map { edge in
      let label = edge.label.map { ", \($0.replacingOccurrences(of: "\n", with: " "))" } ?? ""
      let (from, to) = (name(edge.from), name(edge.to))
      let ends =
        switch (edge.arrowAtStart, edge.arrowAtEnd) {
        case (false, true): "\(from) to \(to)"
        case (true, false): "\(to) to \(from)"
        case (true, true): "\(from) to and from \(to)"
        case (false, false): "\(from) linked with \(to)"
        }
      return ends + label
    }
    let linked = Set(chart.edges.flatMap { [$0.from, $0.to] })
    let alone = chart.nodes.indices.filter { !linked.contains($0) }.map(name)
    spokenDescription = (["Flowchart"] + edges + alone).joined(separator: ". ")
  }

  static let fontSize: CGFloat = 12
  private static let font = NSFont.systemFont(ofSize: fontSize)
  static let lineHeight = ceil(font.ascender - font.descender + font.leading)

  /// The diagram that a code block in `language` describes, or nil when the block is not a Mermaid flowchart
  /// that `MermaidFlowchart` reads.
  static func make(language: String?, source: String) -> MermaidDiagram? {
    guard language?.lowercased() == MermaidFlowchart.language else { return nil }
    if let cached = cache.object(forKey: source as NSString) { return cached.diagram }
    let diagram = MermaidFlowchart.parse(source).map {
      MermaidDiagram(chart: $0, layout: MermaidLayout($0, measure: measure))
    }
    cache.setObject(Box(diagram), forKey: source as NSString)
    return diagram
  }

  /// SwiftUI asks for a view's body each time the model changes. A terminal reads its screen as output
  /// arrives. The cache keeps the layout of recent diagrams, so neither repeats it. A source that fails to parse is cached as nil.
  private static let cache: NSCache<NSString, Box> = {
    let cache = NSCache<NSString, Box>()
    cache.countLimit = 64
    return cache
  }()

  private final class Box {
    let diagram: MermaidDiagram?
    init(_ diagram: MermaidDiagram?) { self.diagram = diagram }
  }

  private static func measure(_ text: String) -> CGSize {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    let width = lines.map { NSAttributedString(string: String($0), attributes: [.font: font]).size().width }.max() ?? 0
    return CGSize(width: ceil(width) + 2, height: CGFloat(lines.count) * lineHeight)
  }
}

/// Draws a Mermaid flowchart at its natural size. Nodes and edges without a `classDef` color take colors that
/// suit the light or dark appearance. Colors from a `classDef` stay as written.
struct MermaidDiagramView: View {
  let diagram: MermaidDiagram
  /// The color behind the diagram, which edge labels take so that the edge stops at the label.
  var background: Color = Color(nsColor: .textBackgroundColor)
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    let palette = Palette(scheme)
    Canvas { context, _ in draw(in: &context, palette: palette) }
      .frame(width: diagram.layout.size.width, height: diagram.layout.size.height)
      .accessibilityElement()
      .accessibilityAddTraits(.isImage)
      .accessibilityLabel(diagram.spokenDescription)
  }

  struct Palette {
    var fill: Color
    var stroke: Color
    var text: Color
    var line: Color

    init(_ scheme: ColorScheme) {
      let hex: [UInt32] =
        scheme == .dark ? [0x2b2f36, 0x6e7681, 0xe6edf3, 0x9da7b3] : [0xf3f4f6, 0x9ca3af, 0x1f2328, 0x6b7280]
      let colors = hex.map { MermaidDiagramView.color(MermaidFlowchart.Color(hex: $0)) }
      (fill, stroke, text, line) = (colors[0], colors[1], colors[2], colors[3])
    }
  }

  private func draw(in context: inout GraphicsContext, palette: Palette) {
    let chart = diagram.chart
    let layout = diagram.layout
    for (edge, route) in zip(chart.edges, layout.edges) {
      drawEdge(edge, route.points, in: &context, color: palette.line)
    }
    for (edge, route) in zip(chart.edges, layout.edges) {
      guard let label = edge.label, let frame = route.label else { continue }
      context.fill(Path(roundedRect: frame, cornerRadius: 3), with: .color(background))
      drawText(label, in: frame, color: palette.text, context: &context)
    }
    for (node, frame) in zip(chart.nodes, layout.nodes) {
      let outline = Self.outline(node.shape, in: frame)
      context.fill(outline.fill, with: .color(node.style.fill.map(Self.color) ?? palette.fill))
      context.stroke(outline.stroke, with: .color(node.style.stroke.map(Self.color) ?? palette.stroke), lineWidth: 1.2)
      var textFrame = frame
      if node.shape == .cylinder { textFrame.origin.y += MermaidLayout.cylinderCap / 2 }
      drawText(node.label, in: textFrame, color: node.style.text.map(Self.color) ?? palette.text, context: &context)
    }
  }

  /// Draws each line of `text` centered in `frame`.
  private func drawText(_ text: String, in frame: CGRect, color: Color, context: inout GraphicsContext) {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    let height = MermaidDiagram.lineHeight
    let top = frame.midY - CGFloat(lines.count) * height / 2
    for (i, line) in lines.enumerated() {
      context.draw(
        Text(verbatim: String(line)).font(.system(size: MermaidDiagram.fontSize)).foregroundColor(color),
        at: CGPoint(x: frame.midX, y: top + (CGFloat(i) + 0.5) * height), anchor: .center)
    }
  }

  private func drawEdge(
    _ edge: MermaidFlowchart.Edge, _ route: [CGPoint], in context: inout GraphicsContext, color: Color
  ) {
    guard route.count >= 2 else { return }
    let head: CGFloat = 8
    var points = route
    // The line stops at the arrowhead's base. A thick line that ran to the tip would show past the arrowhead's sides.
    if edge.arrowAtEnd {
      points[points.count - 1] = Self.pull(route[route.count - 1], toward: route[route.count - 2], by: head)
    }
    if edge.arrowAtStart { points[0] = Self.pull(route[0], toward: route[1], by: head) }
    let path = Self.line(through: points)
    let width: CGFloat = edge.line == .thick ? 3 : 1.4
    let dash: [CGFloat] = edge.line == .dotted ? [4, 3] : []
    context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .butt, dash: dash))
    if edge.arrowAtEnd {
      context.fill(
        Self.arrowhead(at: route[route.count - 1], from: route[route.count - 2], length: head), with: .color(color))
    }
    if edge.arrowAtStart {
      context.fill(Self.arrowhead(at: route[0], from: route[1], length: head), with: .color(color))
    }
  }

  /// The line through `points` with each corner rounded. A corner's curve starts and ends within 8 points of
  /// the corner and within half of each segment, so the line leaves the route only beside a corner. The layout
  /// keeps the route clear of nodes. A looser curve would cut across them.
  static func line(through points: [CGPoint]) -> Path {
    var path = Path()
    path.move(to: points[0])
    for i in points.indices.dropFirst().dropLast() {
      let reach = min(8, distance(points[i - 1], points[i]) / 2, distance(points[i], points[i + 1]) / 2)
      path.addLine(to: pull(points[i], toward: points[i - 1], by: reach))
      path.addQuadCurve(to: pull(points[i], toward: points[i + 1], by: reach), control: points[i])
    }
    path.addLine(to: points[points.count - 1])
    return path
  }

  /// An arrowhead of `length` that points from `other` to `tip`. The two may be closer than `length`.
  static func arrowhead(at tip: CGPoint, from other: CGPoint, length: CGFloat) -> Path {
    let gap = distance(other, tip)
    guard gap > 0 else { return Path() }
    let dx = (tip.x - other.x) / gap
    let dy = (tip.y - other.y) / gap
    let base = CGPoint(x: tip.x - dx * length, y: tip.y - dy * length)
    let half = length * 0.55
    return polygon([
      tip, CGPoint(x: base.x - dy * half, y: base.y + dx * half), CGPoint(x: base.x + dy * half, y: base.y - dx * half),
    ])
  }

  private static func pull(_ point: CGPoint, toward other: CGPoint, by distance: CGFloat) -> CGPoint {
    let dx = other.x - point.x
    let dy = other.y - point.y
    let length = Self.distance(point, other)
    guard length > distance else { return point }
    return CGPoint(x: point.x + dx / length * distance, y: point.y + dy / length * distance)
  }

  private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(b.x - a.x, b.y - a.y) }

  static func color(_ color: MermaidFlowchart.Color) -> Color {
    Color(.sRGB, red: color.red, green: color.green, blue: color.blue)
  }

  /// The path to fill and the path to stroke for a node's shape. They differ only for a cylinder, whose top
  /// rim is a full ellipse.
  static func outline(_ shape: MermaidFlowchart.Shape, in r: CGRect) -> (fill: Path, stroke: Path) {
    switch shape {
    case .rectangle: return same(Path(r))
    case .rounded: return same(Path(roundedRect: r, cornerRadius: MermaidLayout.roundedCorner))
    case .stadium: return same(Path(roundedRect: r, cornerRadius: r.height / 2))
    case .circle: return same(Path(ellipseIn: r))
    case .subroutine:
      var stroke = Path(r)
      stroke.move(to: CGPoint(x: r.minX + 8, y: r.minY))
      stroke.addLine(to: CGPoint(x: r.minX + 8, y: r.maxY))
      stroke.move(to: CGPoint(x: r.maxX - 8, y: r.minY))
      stroke.addLine(to: CGPoint(x: r.maxX - 8, y: r.maxY))
      return (Path(r), stroke)
    case .diamond:
      return same(
        polygon([
          CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.midY), CGPoint(x: r.midX, y: r.maxY),
          CGPoint(x: r.minX, y: r.midY),
        ]))
    case .hexagon:
      let inset = MermaidLayout.hexagonInset(r.size)
      return same(
        polygon([
          CGPoint(x: r.minX + inset, y: r.minY), CGPoint(x: r.maxX - inset, y: r.minY), CGPoint(x: r.maxX, y: r.midY),
          CGPoint(x: r.maxX - inset, y: r.maxY), CGPoint(x: r.minX + inset, y: r.maxY), CGPoint(x: r.minX, y: r.midY),
        ]))
    case .cylinder:
      let cap = MermaidLayout.cylinderCap
      let top = CGRect(x: r.minX, y: r.minY, width: r.width, height: 2 * cap)
      let (rx, k) = (r.width / 2, 0.5523)
      var body = Path()
      body.move(to: CGPoint(x: r.minX, y: r.minY + cap))
      body.addLine(to: CGPoint(x: r.minX, y: r.maxY - cap))
      // The front half of the bottom rim, from left to right through its lowest point.
      let bottom = r.maxY - cap
      body.addCurve(
        to: CGPoint(x: r.midX, y: r.maxY), control1: CGPoint(x: r.minX, y: bottom + k * cap),
        control2: CGPoint(x: r.midX - k * rx, y: r.maxY))
      body.addCurve(
        to: CGPoint(x: r.maxX, y: bottom), control1: CGPoint(x: r.midX + k * rx, y: r.maxY),
        control2: CGPoint(x: r.maxX, y: bottom + k * cap))
      body.addLine(to: CGPoint(x: r.maxX, y: r.minY + cap))
      // The back half of the top rim, from right to left through its highest point.
      body.addCurve(
        to: CGPoint(x: r.midX, y: r.minY), control1: CGPoint(x: r.maxX, y: r.minY + cap - k * cap),
        control2: CGPoint(x: r.midX + k * rx, y: r.minY))
      body.addCurve(
        to: CGPoint(x: r.minX, y: r.minY + cap), control1: CGPoint(x: r.midX - k * rx, y: r.minY),
        control2: CGPoint(x: r.minX, y: r.minY + cap - k * cap))
      body.closeSubpath()
      var stroke = body
      stroke.addEllipse(in: top)
      return (body, stroke)
    }
  }

  private static func same(_ path: Path) -> (fill: Path, stroke: Path) { (path, path) }

  private static func polygon(_ points: [CGPoint]) -> Path {
    var path = Path()
    path.addLines(points)
    path.closeSubpath()
    return path
  }
}
