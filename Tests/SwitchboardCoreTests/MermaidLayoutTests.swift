import Foundation
import Testing

@testable import SwitchboardCore

/// 7 points for each character of the longest line and 16 points for each line, so that sizes do not depend on
/// the machine's fonts.
private func fixedMeasure(_ text: String) -> CGSize {
  let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
  return CGSize(width: 7 * CGFloat(lines.map(\.count).max() ?? 0), height: 16 * CGFloat(lines.count))
}

/// A point this close to a border counts as on it.
private let tolerance: CGFloat = 3

/// The same small chart in each direction, with every shape, labels in both forms, and an edge that skips a rank.
private let directionCharts = ["LR", "RL", "TD", "BT"].map { direction in
  """
  flowchart \(direction)
    A([Start]) -->|go| B[(Store)]
    B -- next --> C(Round)
    A --> C
    C --> D{Done?}
    D -->|yes| E((End))
  """
}

private let allCharts = [MermaidFixtures.storage, MermaidFixtures.removal] + directionCharts

/// A chart whose rank 1 lists Q before P while P's child comes first in rank 2, so that only reordering avoids a
/// crossing.
private let crossingChart = "flowchart TD\n  S --> Q\n  S --> P\n  P --> X\n  Q --> Y"

private struct Placed {
  let chart: Chart
  let layout: MermaidLayout

  init(_ source: String, measure: (String) -> CGSize = fixedMeasure) throws {
    chart = try #require(Chart.parse(source))
    layout = MermaidLayout(chart, measure: measure)
  }

  var bounds: CGRect { CGRect(origin: .zero, size: layout.size) }

  func frame(_ id: String) throws -> CGRect {
    let index = try #require(chart.nodes.firstIndex { $0.id == id }, "no node \(id)")
    return try #require(layout.nodes.indices.contains(index) ? layout.nodes[index] : nil, "no frame for \(id)")
  }

  /// Each node's ID, shape, label, and frame. The layout keeps the flowchart's node order.
  var nodes: [(id: String, shape: Chart.Shape, label: String, frame: CGRect)] {
    zip(chart.nodes, layout.nodes).map { ($0.id, $0.shape, $0.label, $1) }
  }

  /// Each edge's node IDs, label, and route. The layout keeps the flowchart's edge order.
  var edges: [(from: String, to: String, label: String?, route: MermaidLayout.Route)] {
    zip(chart.edges, layout.edges).map { (chart.nodes[$0.from].id, chart.nodes[$0.to].id, $0.label, $1) }
  }

  func shape(_ id: String) throws -> Chart.Shape {
    try #require(chart.nodes.first { $0.id == id }?.shape, "no node \(id)")
  }
}

/// Whether the target frame lies wholly past the source frame in the chart's direction. Y grows downward.
private func follows(_ target: CGRect, _ source: CGRect, in direction: Chart.Direction) -> Bool {
  switch direction {
  case .topDown: target.minY > source.maxY
  case .bottomUp: target.maxY < source.minY
  case .leftRight: target.minX > source.maxX
  case .rightLeft: target.maxX < source.minX
  }
}

/// Whether the label lies in the gap between the source's rank and the target's rank.
private func lies(_ label: CGRect, between source: CGRect, and target: CGRect, in direction: Chart.Direction) -> Bool {
  switch direction {
  case .topDown: label.minY >= source.maxY && label.maxY <= target.minY
  case .bottomUp: label.maxY <= source.minY && label.minY >= target.maxY
  case .leftRight: label.minX >= source.maxX && label.maxX <= target.minX
  case .rightLeft: label.maxX <= source.minX && label.minX >= target.maxX
  }
}

/// Whether two frames overlap along the rank axis, as frames on one rank do.
private func shareARank(_ a: CGRect, _ b: CGRect, in direction: Chart.Direction) -> Bool {
  switch direction {
  case .topDown, .bottomUp: a.minY < b.maxY && b.minY < a.maxY
  case .leftRight, .rightLeft: a.minX < b.maxX && b.minX < a.maxX
  }
}

/// Frames that only touch along an edge do not overlap.
private func overlap(_ a: CGRect, _ b: CGRect) -> Bool { a.insetBy(dx: 0.5, dy: 0.5).intersects(b) }

/// Whether the point lies on the border of the shape drawn in the frame, within the tolerance. The frame is the
/// shape's bounding box. A diamond's border is the rhombus inside it, and a circle's is the ellipse inside it.
private func isOnBorder(_ point: CGPoint, of frame: CGRect, shape: Chart.Shape) -> Bool {
  let dx = abs(point.x - frame.midX)
  let dy = abs(point.y - frame.midY)
  let outerX = frame.width / 2 + tolerance
  let outerY = frame.height / 2 + tolerance
  let innerX = max(frame.width / 2 - tolerance, 0.001)
  let innerY = max(frame.height / 2 - tolerance, 0.001)
  switch shape {
  case .diamond:
    return dx / outerX + dy / outerY <= 1 && dx / innerX + dy / innerY >= 1
  case .circle:
    let outer = pow(dx / outerX, 2) + pow(dy / outerY, 2)
    let inner = pow(dx / innerX, 2) + pow(dy / innerY, 2)
    return outer <= 1 && inner >= 1
  case .stadium:
    let (a, r) = (frame.width / 2, frame.height / 2)
    return abs(dx <= a - r ? dy - r : hypot(dx - (a - r), dy) - r) <= tolerance
  case .hexagon:
    let (a, b) = (frame.width / 2, frame.height / 2)
    let inset = min(b, a / 2)
    let slope = abs(dx + inset * dy / b - a) / (1 + pow(inset / b, 2)).squareRoot()
    return dy <= b + tolerance && min(abs(dy - b), slope) <= tolerance && dx + inset * dy / b <= a + tolerance
  case .cylinder:
    let (a, b, cap) = (frame.width / 2, frame.height / 2, MermaidLayout.cylinderCap)
    if dy <= b - cap { return abs(dx - a) <= tolerance }
    // The distance from the rim's ellipse, measured along the vertical.
    let rim = b - cap + cap * max(0, 1 - pow(dx / a, 2)).squareRoot()
    return dx <= a + tolerance && abs(dy - rim) <= tolerance
  case .rectangle, .rounded, .subroutine:
    return dx <= outerX && dy <= outerY && (dx >= innerX || dy >= innerY)
  }
}

private func segments(_ points: [CGPoint]) -> [(CGPoint, CGPoint)] {
  zip(points, points.dropFirst()).map { ($0, $1) }
}

/// Whether two segments cross at a point inside both. Segments that only touch do not cross.
private func cross(_ p: (CGPoint, CGPoint), _ q: (CGPoint, CGPoint)) -> Bool {
  func turn(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> CGFloat {
    (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
  }
  let d1 = turn(q.0, q.1, p.0)
  let d2 = turn(q.0, q.1, p.1)
  let d3 = turn(p.0, p.1, q.0)
  let d4 = turn(p.0, p.1, q.1)
  return d1 * d2 < 0 && d3 * d4 < 0
}

/// Whether some point of the polyline lies inside the frame, grown by the tolerance.
private func passesThrough(_ points: [CGPoint], _ frame: CGRect) -> Bool {
  let area = frame.insetBy(dx: -tolerance, dy: -tolerance)
  return segments(points).contains { a, b in
    (0...100).contains { step in
      let t = CGFloat(step) / 100
      return area.contains(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
    }
  }
}

private func isFinite(_ point: CGPoint) -> Bool { point.x.isFinite && point.y.isFinite }

@Suite struct MermaidLayoutTests {
  // MARK: - structure of every chart

  @Test(arguments: allCharts)
  func everyNodeAndEdgeIsPlacedOnce(source: String) throws {
    let placed = try Placed(source)

    #expect(placed.layout.nodes.count == placed.chart.nodes.count)
    #expect(placed.layout.edges.count == placed.chart.edges.count)
    #expect(placed.layout.edges.allSatisfy { $0.points.count >= 2 })
  }

  @Test(arguments: allCharts)
  func theLayoutHasAPositiveFiniteSize(source: String) throws {
    let size = try Placed(source).layout.size

    #expect(size.width > 0 && size.width.isFinite)
    #expect(size.height > 0 && size.height.isFinite)
  }

  @Test(arguments: allCharts)
  func everyNodeFrameIsInsideTheLayout(source: String) throws {
    let placed = try Placed(source)
    let bounds = placed.bounds.insetBy(dx: -0.5, dy: -0.5)

    for node in placed.nodes { #expect(bounds.contains(node.frame), "\(node.id)") }
  }

  @Test(arguments: allCharts)
  func noTwoNodeFramesOverlap(source: String) throws {
    let nodes = try Placed(source).nodes

    for (i, a) in nodes.enumerated() {
      for b in nodes[(i + 1)...] { #expect(!overlap(a.frame, b.frame), "\(a.id) and \(b.id)") }
    }
  }

  @Test(arguments: allCharts)
  func everyNodeFrameHoldsItsText(source: String) throws {
    for node in try Placed(source).nodes {
      let text = fixedMeasure(node.label)
      #expect(node.frame.width >= text.width && node.frame.height >= text.height, "\(node.id)")
    }
  }

  @Test(arguments: allCharts)
  func diamondsAndCirclesAreLargerThanTheirText(source: String) throws {
    for node in try Placed(source).nodes where [.diamond, .circle].contains(node.shape) {
      let text = fixedMeasure(node.label)
      let x = text.width / node.frame.width
      let y = text.height / node.frame.height
      // The text's box fits inside the rhombus or ellipse that the frame bounds.
      let fits = node.shape == .diamond ? x + y <= 1 : x * x + y * y <= 1
      #expect(fits, "\(node.id)")
    }
  }

  @Test(arguments: allCharts)
  func eachEdgeGoesInTheChartsDirection(source: String) throws {
    let placed = try Placed(source)

    for edge in placed.edges {
      #expect(
        follows(try placed.frame(edge.to), try placed.frame(edge.from), in: placed.chart.direction),
        "\(edge.from) -> \(edge.to)")
    }
  }

  @Test(arguments: allCharts)
  func eachEdgeStartsOnItsSourcesBorderAndEndsOnItsTargets(source: String) throws {
    let placed = try Placed(source)

    for edge in placed.edges {
      let first = try #require(edge.route.points.first)
      let last = try #require(edge.route.points.last)
      #expect(isOnBorder(first, of: try placed.frame(edge.from), shape: try placed.shape(edge.from)), "\(edge.from)")
      #expect(isOnBorder(last, of: try placed.frame(edge.to), shape: try placed.shape(edge.to)), "\(edge.to)")
    }
  }

  @Test(arguments: allCharts)
  func everyEdgePointIsInsideTheLayout(source: String) throws {
    let placed = try Placed(source)
    let bounds = placed.bounds.insetBy(dx: -0.5, dy: -0.5)

    for route in placed.layout.edges {
      #expect(route.points.allSatisfy { isFinite($0) && bounds.contains($0) })
    }
  }

  // MARK: - edge labels

  @Test(arguments: allCharts)
  func onlyLabeledEdgesHaveALabelFrame(source: String) throws {
    for edge in try Placed(source).edges {
      #expect((edge.label != nil) == (edge.route.label != nil), "\(edge.from) -> \(edge.to)")
    }
  }

  @Test(arguments: allCharts)
  func eachLabelFrameHoldsItsTextInsideTheLayout(source: String) throws {
    let placed = try Placed(source)
    let bounds = placed.bounds.insetBy(dx: -0.5, dy: -0.5)

    for edge in placed.edges {
      guard let label = edge.label, let frame = edge.route.label else { continue }
      let text = fixedMeasure(label)
      #expect(frame.width >= text.width && frame.height >= text.height, "\(label)")
      #expect(bounds.contains(frame), "\(label)")
    }
  }

  @Test(arguments: allCharts)
  func edgeLabelsDoNotOverlapNodes(source: String) throws {
    let placed = try Placed(source)

    for edge in placed.edges {
      guard let label = edge.route.label else { continue }
      for node in placed.nodes { #expect(!overlap(label, node.frame), "\(edge.label ?? "") and \(node.id)") }
    }
  }

  @Test(arguments: allCharts)
  func edgeLabelsDoNotOverlapEachOther(source: String) throws {
    let labels = try Placed(source).edges.compactMap { edge in edge.route.label.map { (edge.label ?? "", $0) } }

    for (i, a) in labels.enumerated() {
      for b in labels[(i + 1)...] { #expect(!overlap(a.1, b.1), "\(a.0) and \(b.0)") }
    }
  }

  @Test(arguments: allCharts)
  func eachLabelSitsOnItsEdgeBetweenTheEdgesRanks(source: String) throws {
    let placed = try Placed(source)

    for edge in placed.edges {
      guard let label = edge.route.label else { continue }
      let from = try placed.frame(edge.from)
      let to = try placed.frame(edge.to)
      #expect(lies(label, between: from, and: to, in: placed.chart.direction), "\(edge.label ?? "")")
      #expect(passesThrough(edge.route.points, label), "\(edge.label ?? "")")
    }
  }

  // MARK: - ranks and order

  @Test func theStorageDiagramPutsTheSourcesOnOneRankAndTheStoresOnTheNext() throws {
    let placed = try Placed(MermaidFixtures.storage)
    let sources = try ["Editor", "Insights", "Flags"].map(placed.frame)
    let stores = try ["CH", "PG"].map(placed.frame)

    #expect(shareARank(sources[0], sources[1], in: .leftRight))
    #expect(shareARank(sources[1], sources[2], in: .leftRight))
    #expect(shareARank(stores[0], stores[1], in: .leftRight))
    #expect(!shareARank(sources[0], stores[0], in: .leftRight))
  }

  @Test func theRemovalDiagramRanksNodesByTheirLongestPathFromTheSource() throws {
    let placed = try Placed(MermaidFixtures.removal)
    let frame = placed.frame

    #expect(shareARank(try frame("R"), try frame("C"), in: .topDown))
    #expect(shareARank(try frame("OK"), try frame("BAD"), in: .topDown))
    #expect(follows(try frame("D"), try frame("R"), in: .topDown))
    #expect(follows(try frame("OK"), try frame("D"), in: .topDown))
  }

  @Test func anEdgeThatSkipsARankStillGoesForward() throws {
    let placed = try Placed("flowchart TD\n  A --> B\n  B --> C\n  A --> C")

    #expect(follows(try placed.frame("B"), try placed.frame("A"), in: .topDown))
    #expect(follows(try placed.frame("C"), try placed.frame("B"), in: .topDown))
  }

  @Test(arguments: [MermaidFixtures.storage, MermaidFixtures.removal, crossingChart])
  func edgesThatShareNoNodeDoNotCross(source: String) throws {
    let edges = try Placed(source).edges

    for (i, a) in edges.enumerated() {
      for b in edges[(i + 1)...] {
        guard Set([a.from, a.to]).isDisjoint(with: [b.from, b.to]) else { continue }
        let crossing = segments(a.route.points).contains { p in segments(b.route.points).contains { q in cross(p, q) } }
        #expect(!crossing, "\(a.from) -> \(a.to) and \(b.from) -> \(b.to)")
      }
    }
  }

  // MARK: - cycles and loops

  @Test func aCycleBreaksAtItsBackEdgeAndStillLaysOut() throws {
    let placed = try Placed("flowchart TD\n  S --> A\n  A --> B\n  B --> A")

    #expect(follows(try placed.frame("A"), try placed.frame("S"), in: .topDown))
    #expect(follows(try placed.frame("B"), try placed.frame("A"), in: .topDown))
    #expect(!overlap(try placed.frame("A"), try placed.frame("B")))
    #expect(placed.layout.edges.allSatisfy { $0.points.count >= 2 && $0.points.allSatisfy(isFinite) })
  }

  @Test func aCycleWithNoSourceStillLaysOut() throws {
    let placed = try Placed("flowchart LR\n  A --> B\n  B --> C\n  C --> A")
    let nodes = placed.nodes

    #expect(nodes.count == 3)
    for (i, a) in nodes.enumerated() {
      #expect(placed.bounds.insetBy(dx: -0.5, dy: -0.5).contains(a.frame), "\(a.id)")
      for b in nodes[(i + 1)...] { #expect(!overlap(a.frame, b.frame), "\(a.id) and \(b.id)") }
    }
    #expect(placed.layout.edges.allSatisfy { $0.points.count >= 2 && $0.points.allSatisfy(isFinite) })
  }

  @Test func aSelfLoopStartsAndEndsOnItsNode() throws {
    let placed = try Placed("flowchart TD\n  A --> A\n  A --> B")
    let loop = try #require(placed.layout.edges.first)
    let a = try placed.frame("A")

    #expect(isOnBorder(try #require(loop.points.first), of: a, shape: .rectangle))
    #expect(isOnBorder(try #require(loop.points.last), of: a, shape: .rectangle))
    #expect(loop.points.allSatisfy { isFinite($0) && placed.bounds.insetBy(dx: -0.5, dy: -0.5).contains($0) })
    #expect(follows(try placed.frame("B"), a, in: .topDown))
  }

  // MARK: - measuring

  @Test(arguments: allCharts)
  func theSameChartLaysOutTheSameWayTwice(source: String) throws {
    let chart = try #require(Chart.parse(source))

    #expect(MermaidLayout(chart, measure: fixedMeasure) == MermaidLayout(chart, measure: fixedMeasure))
  }

  @Test func widerTextGivesWiderNodesAndAWiderLayout() throws {
    let narrow = try Placed(MermaidFixtures.removal)
    let wide = try Placed(MermaidFixtures.removal) { text in
      let size = fixedMeasure(text)
      return CGSize(width: size.width * 2, height: size.height)
    }

    for (a, b) in zip(narrow.nodes, wide.nodes) { #expect(b.frame.width > a.frame.width, "\(a.id)") }
    #expect(wide.layout.size.width > narrow.layout.size.width)
  }

  // MARK: - outlines, loops, and bypasses

  @Test(arguments: ["([Out])", "[(Out)]", "{{Out}}", "((Out))", "{Out}"])
  func anArrowFromTheSideEndsOnTheOutlineOfTheShape(node: String) throws {
    let placed = try Placed("flowchart LR\n  A --> Z\(node)\n  B --> Z\n  C --> Z\n  D --> Z\n  E --> Z")
    let z = try placed.frame("Z")

    for edge in placed.edges {
      let tip = try #require(edge.route.points.last)
      #expect(isOnBorder(tip, of: z, shape: try placed.shape("Z")), "\(edge.from) at \(tip) in \(z)")
    }
  }

  @Test(arguments: ["A", "A([Loop])", "A[(Loop)]", "A{{Loop}}", "A((Loop))", "A{Loop}"])
  func aSelfLoopStartsAndEndsOnTheOutlineOfTheShape(node: String) throws {
    let placed = try Placed("flowchart TD\n  \(node) --> A")
    let loop = try #require(placed.layout.edges.first)
    let a = try placed.frame("A")

    #expect(isOnBorder(try #require(loop.points.first), of: a, shape: try placed.shape("A")))
    #expect(isOnBorder(try #require(loop.points.last), of: a, shape: try placed.shape("A")))
  }

  @Test(arguments: [
    "flowchart TD\n  A -->|retry| A\n  B", "flowchart BT\n  A -->|retry| A\n  B",
    "flowchart LR\n  A -->|retry| A\n  A --> B", "flowchart RL\n  A -->|retry| A\n  B --> A",
    "flowchart LR\n  A -->|a much longer retry label| A\n  A --> B", "flowchart TD\n  A --> A\n  B",
    "flowchart TD\n  A -->|one<br>two<br>three<br>four| A\n  A --> B",
  ])
  func aSelfLoopAndItsLabelStayClearOfTheOtherNodes(source: String) throws {
    let placed = try Placed(source)
    let loop = try #require(placed.layout.edges.first)
    let b = try placed.frame("B")

    if let label = loop.label {
      #expect(!overlap(label, b), "\(label) and \(b)")
      #expect(!overlap(label, try placed.frame("A")))
      #expect(placed.bounds.insetBy(dx: -0.5, dy: -0.5).contains(label))
    }
    #expect(!passesThrough(loop.points, b))
  }

  @Test(arguments: ["TD", "BT", "LR", "RL"])
  func twoSelfLoopsOnOneNodeKeepTheirOwnRoutesAndLabels(direction: String) throws {
    let placed = try Placed("flowchart \(direction)\n  A -->|retry| A\n  A -->|abort| A\n  A --> B")
    let (retry, abort) = (placed.layout.edges[0], placed.layout.edges[1])
    let labels = [try #require(retry.label), try #require(abort.label)]

    #expect(!overlap(labels[0], labels[1]))
    #expect(!segments(retry.points).contains { a in segments(abort.points).contains { cross(a, $0) } })
    #expect(Set(retry.points.map { "\($0)" }).isDisjoint(with: abort.points.map { "\($0)" }))
    for label in labels {
      #expect(!overlap(label, try placed.frame("A")))
      #expect(!overlap(label, try placed.frame("B")))
      #expect(placed.bounds.insetBy(dx: -0.5, dy: -0.5).contains(label))
    }
  }

  @Test(arguments: ["TD", "BT", "LR", "RL"])
  func aLabelOnOneOfTwoSelfLoopsSitsNearestItsOwnLoop(direction: String) throws {
    let first = try Placed("flowchart \(direction)\n  A -.->|retry| A\n  A ==> A").layout.edges
    let second = try Placed("flowchart \(direction)\n  A -.-> A\n  A ==>|retry| A").layout.edges
    func gap(_ route: MermaidLayout.Route, to label: CGRect) -> CGFloat {
      route.points.map { hypot($0.x - label.midX, $0.y - label.midY) }.min() ?? .infinity
    }

    let label = try #require(first[0].label)
    #expect(gap(first[0], to: label) < gap(first[1], to: label))
    let moved = try #require(second[1].label)
    #expect(gap(second[1], to: moved) < gap(second[0], to: moved))
    #expect(first[0].points != second[0].points)
  }

  @Test(arguments: ["TD", "BT", "LR", "RL"])
  func edgesThatEnterOneSideOfANodeEndApart(direction: String) throws {
    let placed = try Placed(
      """
      flowchart \(direction)
        A --> T
        B --- T
        C & D & E --> T
        E --> X[Notify the background worker that the job is ready]
      """)
    let into = placed.edges.filter { $0.to == "T" }.map(\.route.points)

    try #require(into.count == 5)
    for (i, a) in into.enumerated() {
      for b in into[(i + 1)...] {
        let (p, q) = (try #require(a.last), try #require(b.last))
        #expect(hypot(p.x - q.x, p.y - q.y) > 2, "\(a) and \(b)")
        #expect(!segments(a).contains { s in segments(b).contains { $0 == s } }, "\(a) and \(b)")
      }
    }
  }

  @Test(arguments: ["TD", "BT", "LR", "RL"])
  func aSelfLoopAndItsLabelStayOffTheNodesOtherEdges(direction: String) throws {
    let placed = try Placed("flowchart \(direction)\n  A -->|retry| A\n  A --> B\n  C --> A\n  A --> D")
    let loop = try #require(placed.layout.edges.first)
    let label = try #require(loop.label)

    for edge in placed.layout.edges.dropFirst() {
      #expect(!passesThrough(edge.points, label), "\(edge.points) and \(label)")
      #expect(!segments(edge.points).contains { a in segments(loop.points).contains { cross(a, $0) } })
    }
  }

  @Test(arguments: ["TD", "BT", "LR", "RL"])
  func anEdgeStaysClearOfTheOtherNodesOnItsOwnRanks(direction: String) throws {
    let large = (0..<6).map { _ in String(repeating: "W", count: 40) }.joined(separator: "<br>")
    let placed = try Placed(
      "flowchart \(direction)\n  A\n  B[\(large)]\n  C\n  A --> D\n  C -->|later<br>later| D\n  D --> E[\(large)]\n  F --> G"
    )
    let b = try placed.frame("B").insetBy(dx: 0.5, dy: 0.5)

    for edge in placed.edges {
      let inside = segments(edge.route.points).contains { p, q in
        (0...200).contains {
          b.contains(CGPoint(x: p.x + (q.x - p.x) * CGFloat($0) / 200, y: p.y + (q.y - p.y) * CGFloat($0) / 200))
        }
      }
      #expect(!inside, "\(edge.from) to \(edge.to): \(edge.route.points) in \(b)")
      for (p, q) in segments(edge.route.points) { #expect(hypot(q.x - p.x, q.y - p.y) > 0.5) }
    }
  }

  @Test func anArrowAtTheCornerOfARoundedNodeEndsOnTheCornersArc() {
    let frame = CGRect(x: 0, y: 0, width: 80, height: 34)
    let radius = MermaidLayout.roundedCorner
    let corner = MermaidLayout.border(of: frame, shape: .rounded, toward: CGPoint(x: 440, y: 187))
    let side = MermaidLayout.border(of: frame, shape: .rounded, toward: CGPoint(x: 440, y: 17))

    #expect(abs(hypot(corner.x - (frame.maxX - radius), corner.y - (frame.maxY - radius)) - radius) < 0.01)
    #expect(side == CGPoint(x: 80, y: 17))
  }

  @Test(arguments: ["TD", "BT", "LR", "RL"])
  func anEdgeThatSkipsARankStaysClearOfALargeNodeOnThatRank(direction: String) throws {
    let large = (0..<8).map { _ in String(repeating: "W", count: 90) }.joined(separator: "<br>")
    let placed = try Placed("flowchart \(direction)\n  A --> B[\(large)]\n  B --> C\n  A -->|skip| C")
    let skip = try #require(placed.edges.last)

    #expect(!passesThrough(skip.route.points, try placed.frame("B")))
  }
}
