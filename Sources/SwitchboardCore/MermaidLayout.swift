import Foundation

/// Where a `MermaidFlowchart`'s nodes, edges, and edge labels go, in points with the origin at the top left.
///
/// The layout puts nodes in ranks along the chart's direction, so every edge that is not part of a cycle points
/// from one rank to a later one. Each edge label sits in the space between two ranks, and an edge that skips
/// ranks passes through a point in each rank it crosses. Within a rank, the order of the nodes follows their
/// neighbors' order, which keeps edge crossings few.
public struct MermaidLayout: Equatable, Sendable {
  public struct Route: Equatable, Sendable {
    /// From the source node's border to the target node's border. The line through these points crosses each
    /// rank that the edge skips straight along the chart's direction, clear of that rank's nodes. Inside the
    /// ranks of its own nodes, it stays within each node's extent across the rank.
    public var points: [CGPoint]
    /// The frame of the edge's label, with its padding, or nil for an edge with no label.
    public var label: CGRect?
  }

  public var size: CGSize
  /// The frame of each node, in the order of the chart's nodes.
  public var nodes: [CGRect]
  /// The route of each edge, in the order of the chart's edges.
  public var edges: [Route]

  static let nodePadding = CGSize(width: 14, height: 9)
  static let labelPadding: CGFloat = 4
  /// The space between two items of a rank.
  static let itemGap: CGFloat = 24
  /// The space between a rank and the label row after it. Two of them separate ranks that have no labels.
  static let rankGap: CGFloat = 24
  static let margin: CGFloat = 8
  /// The vertical radius of a cylinder's elliptical top and bottom.
  public static let cylinderCap: CGFloat = 7
  /// The radius of a rounded node's corners.
  public static let roundedCorner: CGFloat = 6
  /// How far a self-loop runs out from the frame of its node.
  static let loopReach: CGFloat = 20

  /// How far a hexagon's top and bottom sides stop short of each end of a frame of this size.
  public static func hexagonInset(_ size: CGSize) -> CGFloat { min(size.height / 2, size.width / 4) }

  /// `measure` gives the size of a label's text, whose lines `\n` separates.
  public init(_ chart: MermaidFlowchart, measure: (String) -> CGSize) {
    let vertical = chart.direction == .topDown || chart.direction == .bottomUp
    let sizes = chart.nodes.map { Self.nodeSize($0, text: measure($0.label)) }
    let labelSizes = chart.edges.map { edge in
      edge.label.map { label in
        let text = measure(label)
        return CGSize(width: text.width + 2 * Self.labelPadding, height: text.height + 2 * Self.labelPadding)
      }
    }
    // In flow coordinates, `across` runs along a rank and `along` runs from rank to rank.
    func flow(_ size: CGSize) -> (across: CGFloat, along: CGFloat) {
      vertical ? (size.width, size.height) : (size.height, size.width)
    }

    // A node's self-loops and their labels sit beside the node across its rank, where none of the node's other
    // edges run. The node's item is larger by that room, and the node takes the start of the item, so no other
    // node takes that room.
    let loops = Dictionary(grouping: chart.edges.indices.filter { chart.edges[$0].from == chart.edges[$0].to }) {
      chart.edges[$0].from
    }
    var loopRoom = Array(repeating: (across: CGFloat.zero, along: CGFloat.zero), count: chart.nodes.count)
    for (node, edges) in loops {
      let labels = edges.compactMap { labelSizes[$0] }.map(flow)
      loopRoom[node] = (
        Self.loopReach * CGFloat(edges.count) + (labels.map(\.across).max().map { Self.labelPadding + $0 } ?? 0),
        labels.map(\.along).reduce(0, +)
      )
    }

    var graph = LayeredGraph(nodeCount: chart.nodes.count)
    for (i, size) in sizes.map(flow).enumerated() {
      graph.items[i].size = (size.across + loopRoom[i].across, max(size.along, loopRoom[i].along))
    }
    let ranks = Self.ranks(chart)
    for (i, rank) in ranks.enumerated() { graph.items[i].slot = 2 * rank }
    var chains: [[Int]?] = []
    for (e, edge) in chart.edges.enumerated() {
      guard edge.from != edge.to else {
        chains.append(nil)
        continue
      }
      let reversed = ranks[edge.to] < ranks[edge.from]
      let (top, bottom) = reversed ? (edge.to, edge.from) : (edge.from, edge.to)
      var chain = graph.chain(from: top, to: bottom, label: labelSizes[e].map(flow))
      if reversed { chain.reverse() }
      chains.append(chain)
    }
    graph.order()
    graph.placeAcross()
    graph.placeAlong()

    func point(_ across: CGFloat, _ along: CGFloat) -> CGPoint {
      switch chart.direction {
      case .topDown: CGPoint(x: across, y: along)
      case .bottomUp: CGPoint(x: across, y: -along)
      case .leftRight: CGPoint(x: along, y: across)
      case .rightLeft: CGPoint(x: -along, y: across)
      }
    }
    func center(_ item: Int) -> CGPoint { point(graph.items[item].across, graph.items[item].along) }
    func frame(_ item: Int, size: CGSize) -> CGRect {
      let c = center(item)
      return CGRect(x: c.x - size.width / 2, y: c.y - size.height / 2, width: size.width, height: size.height)
    }

    var nodes = sizes.enumerated().map { i, size in
      let shift = -loopRoom[i].across / 2
      return frame(i, size: size).offsetBy(dx: vertical ? shift : 0, dy: vertical ? 0 : shift)
    }
    var routes = Array(repeating: Route(points: [], label: nil), count: chart.edges.count)
    for (node, edges) in loops {
      let made = Self.loops(
        around: nodes[node], shape: chart.nodes[node].shape, labels: edges.map { labelSizes[$0] }, vertical: vertical)
      for (e, route) in zip(edges, made) { routes[e] = route }
    }
    // Inside its own slot, an edge stays within its node's extent across the slot, so it clears the slot's other
    // nodes and the node's own loops. An `End` is where one end of an edge crosses the side of its node's slot.
    struct End {
      var node: Int
      var side: CGFloat
      /// Where the straight line from the node's center to the edge's next point crosses the side.
      var across: CGFloat
      /// `across`, moved into the node's extent.
      var kept: CGFloat
      var spread = false
    }
    func extent(_ node: Int) -> (center: CGFloat, half: CGFloat) {
      (graph.items[node].across - loopRoom[node].across / 2, flow(sizes[node]).across / 2)
    }
    func end(_ node: Int, toward next: (across: CGFloat, along: CGFloat)) -> End {
      let item = graph.items[node]
      let (center, half) = extent(node)
      let side = item.along + (next.along > item.along ? item.depth : -item.depth) / 2
      let across = center + (next.across - center) * (side - item.along) / (next.along - item.along)
      return End(node: node, side: side, across: across, kept: min(max(across, center - half), center + half))
    }
    var paths = Array(repeating: [(across: CGFloat, along: CGFloat)](), count: chart.edges.count)
    // The key is an edge and 0 for its source's end or 1 for its target's end.
    var ends: [[Int]: End] = [:]
    for (e, edge) in chart.edges.enumerated() {
      guard let chain = chains[e] else { continue }
      let forward = graph.items[edge.to].along > graph.items[edge.from].along
      // The edge crosses each slot between its ends at one place across the slot, from the slot's near side to
      // its far side. A line to the slot's center alone would cut the corner of a deep node beside it.
      paths[e] = chain.dropFirst().dropLast().flatMap { item -> [(across: CGFloat, along: CGFloat)] in
        let placed = graph.items[item]
        let half = (forward ? placed.depth : -placed.depth) / 2
        guard half != 0 else { return [(placed.across, placed.along)] }
        return [(placed.across, placed.along - half), (placed.across, placed.along + half)]
      }
      if let next = paths[e].first { ends[[e, 0]] = end(edge.from, toward: next) }
      if let next = paths[e].last { ends[[e, 1]] = end(edge.to, toward: next) }
    }
    // Two ends that the extent keeps at one place would share the line from there to the node. An arrowhead
    // on that line would belong to both edges. All the ends on that side of the node then take places spread
    // evenly over the extent, in the order of their lines.
    let sides = Dictionary(grouping: ends.keys) { key -> [Int] in
      let end = ends[key]!
      return [end.node, end.side > graph.items[end.node].along ? 1 : 0]
    }
    for keys in sides.values where Set(keys.map { ends[$0]!.kept }).count < keys.count {
      let (center, half) = extent(ends[keys[0]]!.node)
      let ordered = keys.sorted { (ends[$0]!.across, $0[0]) < (ends[$1]!.across, $1[0]) }
      for (i, key) in ordered.enumerated() {
        ends[key]!.kept = center - half + 2 * half * CGFloat(i + 1) / CGFloat(keys.count + 1)
        ends[key]!.spread = true
      }
    }
    // The point on the slot's side where an end turns toward its node, for an end that is not on the straight
    // line.
    func bend(_ end: End?) -> [CGPoint] {
      guard let end, end.spread || end.kept != end.across else { return [] }
      return [point(end.kept, end.side)]
    }
    // A spread end runs straight along the chart's direction to the node. The spread ends meet the node apart.
    func aim(_ end: End?, else other: CGPoint) -> CGPoint {
      guard let end, end.spread else { return other }
      let item = graph.items[end.node]
      let half = flow(sizes[end.node]).along / 2
      return point(end.kept, item.along + (end.side > item.along ? half : -half))
    }
    for (e, edge) in chart.edges.enumerated() {
      guard let chain = chains[e] else { continue }
      let source = nodes[edge.from]
      let target = nodes[edge.to]
      let (from, to) = (ends[[e, 0]], ends[[e, 1]])
      let inner = bend(from) + paths[e].map { point($0.across, $0.along) } + bend(to)
      let first = Self.border(
        of: source, shape: chart.nodes[edge.from].shape,
        toward: aim(from, else: inner.first ?? CGPoint(x: target.midX, y: target.midY)))
      let last = Self.border(
        of: target, shape: chart.nodes[edge.to].shape,
        toward: aim(to, else: inner.last ?? CGPoint(x: source.midX, y: source.midY)))
      // A bend on the node's border adds a segment with no length, which gives an arrowhead no direction.
      let apart = inner.filter { p in [first, last].allSatisfy { hypot(p.x - $0.x, p.y - $0.y) > 0.5 } }
      let label = labelSizes[e].flatMap { size in
        chain.first { graph.items[$0].isLabel }.map { frame($0, size: size) }
      }
      routes[e] = Route(points: [first] + apart + [last], label: label)
    }

    // Moves everything so the top left of the drawing sits at the margin.
    let all = nodes + routes.compactMap(\.label) + routes.flatMap(\.points).map { CGRect(origin: $0, size: .zero) }
    let bounds = all.dropFirst().reduce(all.first ?? .zero) { $0.union($1) }
    let dx = Self.margin - bounds.minX
    let dy = Self.margin - bounds.minY
    nodes = nodes.map { $0.offsetBy(dx: dx, dy: dy) }
    routes = routes.map { route in
      Route(
        points: route.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }, label: route.label?.offsetBy(dx: dx, dy: dy))
    }
    self.size = CGSize(width: bounds.width + 2 * Self.margin, height: bounds.height + 2 * Self.margin)
    self.nodes = nodes
    self.edges = routes
  }

  /// A node's size, large enough that its shape holds its text.
  static func nodeSize(_ node: MermaidFlowchart.Node, text: CGSize) -> CGSize {
    let (w, h) = (text.width, text.height)
    let (px, py) = (nodePadding.width, nodePadding.height)
    switch node.shape {
    case .rectangle, .rounded: return CGSize(width: w + 2 * px, height: h + 2 * py)
    case .stadium, .hexagon: return CGSize(width: w + 2 * px + h, height: h + 2 * py)
    case .subroutine: return CGSize(width: w + 2 * px + 16, height: h + 2 * py)
    case .cylinder: return CGSize(width: w + 2 * px, height: h + 2 * py + 2 * cylinderCap)
    case .circle:
      let d = (w * w + h * h).squareRoot() + py
      return CGSize(width: d, height: d)
    case .diamond:
      // The text's corner touches the diamond's edge when (w / 2) / a + (h / 2) / b = 1, for half widths a and b.
      let b = h + py
      let a = (w / 2) / (1 - (h / 2) / b) + px / 2
      return CGSize(width: 2 * a, height: 2 * b)
    }
  }

  /// Where the segment from the center of `frame` toward `point` leaves the node's shape.
  static func border(of frame: CGRect, shape: MermaidFlowchart.Shape, toward point: CGPoint) -> CGPoint {
    let c = CGPoint(x: frame.midX, y: frame.midY)
    let dx = point.x - c.x
    let dy = point.y - c.y
    guard dx != 0 || dy != 0 else { return c }
    let (a, b) = (frame.width / 2, frame.height / 2)
    var t: CGFloat
    switch shape {
    case .diamond:
      t = 1 / (abs(dx) / a + abs(dy) / b)
    case .circle:
      t = a / (dx * dx + dy * dy).squareRoot()
    default:
      t = min(dx == 0 ? .infinity : a / abs(dx), dy == 0 ? .infinity : b / abs(dy))
    }
    // A point inside the node is its own border point.
    t = min(t, 1)
    if [.rounded, .stadium, .hexagon, .cylinder].contains(shape) {
      // These outlines lie inside the frame, so the search runs from the center to the frame's border.
      var inside: CGFloat = 0
      for _ in 0..<24 {
        let middle = (inside + t) / 2
        if holds(shape, a, b, abs(middle * dx), abs(middle * dy)) { inside = middle } else { t = middle }
      }
    }
    return CGPoint(x: c.x + t * dx, y: c.y + t * dy)
  }

  /// Whether a rounded rectangle, stadium, hexagon, or cylinder with half width `a` and half height `b` holds
  /// the point `x` right of its center and `y` below it. The point lies inside the shape's frame.
  private static func holds(_ shape: MermaidFlowchart.Shape, _ a: CGFloat, _ b: CGFloat, _ x: CGFloat, _ y: CGFloat)
    -> Bool
  {
    switch shape {
    case .rounded:
      let r = roundedCorner
      return x <= a - r || y <= b - r || hypot(x - (a - r), y - (b - r)) <= r
    case .stadium:
      return x <= a - b || hypot(x - (a - b), y) <= b
    case .hexagon:
      return x + hexagonInset(CGSize(width: 2 * a, height: 2 * b)) * y / b <= a
    case .cylinder:
      let side = b - cylinderCap
      return y <= side || pow(x / a, 2) + pow((y - side) / cylinderCap, 2) <= 1
    default:
      return true
    }
  }

  /// The edges from a node to itself, one for each of `labels`. In a `vertical` chart, which runs down or up,
  /// each edge leaves the right side of the node's shape and comes back to it. Each runs further out than the
  /// one before it and meets the node further from its middle, so no two of them cross. The labels sit past
  /// the last edge, one below another. The edges with a label run outside the edges without one, so the edge
  /// nearest the labels has one of them. In a chart that runs left or right, the edges leave the bottom side,
  /// and the labels sit side by side below them.
  static func loops(around frame: CGRect, shape: MermaidFlowchart.Shape, labels: [CGSize?], vertical: Bool)
    -> [Route]
  {
    // The code below places the loops to the right of the node. `turn` swaps the axes for a chart that runs left
    // or right, which puts them below.
    func turn(_ p: CGPoint) -> CGPoint { vertical ? p : CGPoint(x: p.y, y: p.x) }
    let center = turn(CGPoint(x: frame.midX, y: frame.midY))
    let half = turn(CGPoint(x: frame.width / 2, y: frame.height / 2))
    let sizes = labels.map { turn(CGPoint(x: $0?.width ?? 0, y: $0?.height ?? 0)) }
    let count = CGFloat(labels.count)
    let labelX = center.x + half.x + loopReach * count + labelPadding
    var labelY = center.y - sizes.map(\.y).reduce(0, +) / 2
    let order = labels.indices.filter { labels[$0] == nil } + labels.indices.filter { labels[$0] != nil }
    var routes = Array(repeating: Route(points: [], label: nil), count: labels.count)
    for (place, k) in order.enumerated() {
      let out = center.x + half.x + loopReach * CGFloat(place + 1)
      let spread = half.y * CGFloat(place + 1) / (count + 1)
      func onBorder(_ y: CGFloat) -> CGPoint {
        turn(border(of: frame, shape: shape, toward: turn(CGPoint(x: out, y: y))))
      }
      let (start, end) = (onBorder(center.y - spread), onBorder(center.y + spread))
      let points = [start, CGPoint(x: out, y: start.y), CGPoint(x: out, y: end.y), end].map(turn)
      let label = labels[k].map { CGRect(origin: turn(CGPoint(x: labelX, y: labelY)), size: $0) }
      labelY += sizes[k].y
      routes[k] = Route(points: points, label: label)
    }
    return routes
  }

  /// Each node's rank: the length of the longest path to it from a node with no incoming edge. The edges that
  /// close a cycle, which a depth-first walk in the order of the nodes finds, count backward.
  static func ranks(_ chart: MermaidFlowchart) -> [Int] {
    let n = chart.nodes.count
    var outgoing = Array(repeating: [(edge: Int, to: Int)](), count: n)
    for (e, edge) in chart.edges.enumerated() where edge.from != edge.to {
      outgoing[edge.from].append((e, edge.to))
    }
    var reversed = Set<Int>()
    var state = Array(repeating: 0, count: n)  // 0 unvisited, 1 on the stack, 2 done
    for root in 0..<n where state[root] == 0 {
      // An explicit stack, so a long chain cannot overflow the thread's stack.
      var stack = [(node: root, next: 0)]
      state[root] = 1
      while let top = stack.last {
        if top.next < outgoing[top.node].count {
          stack[stack.count - 1].next += 1
          let (edge, to) = outgoing[top.node][top.next]
          if state[to] == 1 {
            reversed.insert(edge)
          } else if state[to] == 0 {
            state[to] = 1
            stack.append((to, 0))
          }
        } else {
          state[top.node] = 2
          stack.removeLast()
        }
      }
    }
    var incoming = Array(repeating: 0, count: n)
    var forward = Array(repeating: [Int](), count: n)
    for (e, edge) in chart.edges.enumerated() where edge.from != edge.to {
      let (from, to) = reversed.contains(e) ? (edge.to, edge.from) : (edge.from, edge.to)
      forward[from].append(to)
      incoming[to] += 1
    }
    var rank = Array(repeating: 0, count: n)
    var ready = (0..<n).filter { incoming[$0] == 0 }
    var head = 0
    while head < ready.count {
      let node = ready[head]
      head += 1
      for to in forward[node] {
        rank[to] = max(rank[to], rank[node] + 1)
        incoming[to] -= 1
        if incoming[to] == 0 { ready.append(to) }
      }
    }
    return rank
  }
}

/// The nodes of a chart, the label of each labeled edge, and a point for each rank an edge crosses, in slots.
/// Nodes sit in even slots, `2 * rank`, and labels in the odd slot after their edge's source.
struct LayeredGraph {
  struct Item {
    var slot = 0
    var size: (across: CGFloat, along: CGFloat) = (0, 0)
    var isLabel = false
    var across: CGFloat = 0
    var along: CGFloat = 0
    /// The depth of the item's slot, which is the depth of the slot's deepest item.
    var depth: CGFloat = 0
  }

  var items: [Item]
  /// Pairs of items in adjacent slots, the first in the lower slot.
  var links: [(upper: Int, lower: Int)] = []
  var layers: [[Int]] = []

  init(nodeCount: Int) { items = Array(repeating: Item(), count: nodeCount) }

  /// Adds the items an edge passes through from `from` to `to`, in a later slot, and returns the items of the
  /// edge in order. A label item takes the middle odd slot.
  mutating func chain(from: Int, to: Int, label: (across: CGFloat, along: CGFloat)?) -> [Int] {
    let (fromSlot, toSlot) = (items[from].slot, items[to].slot)
    var chain = [from]
    let middle = fromSlot + 1 + 2 * ((toSlot - fromSlot - 1) / 4)
    if fromSlot + 1 < toSlot {
      for slot in (fromSlot + 1)..<toSlot {
        var item = Item(slot: slot)
        if let label, slot == middle {
          item.size = label
          item.isLabel = true
        }
        items.append(item)
        chain.append(items.count - 1)
      }
    }
    chain.append(to)
    for (a, b) in zip(chain, chain.dropFirst()) { links.append((a, b)) }
    return chain
  }

  /// Orders each slot's items by the average position of their neighbors, sweeping down and up, and keeps the
  /// order with the fewest crossings.
  mutating func order() {
    let slots = (items.map(\.slot).max() ?? 0) + 1
    layers = Array(repeating: [], count: slots)
    for (i, item) in items.enumerated() { layers[item.slot].append(i) }
    var up = Array(repeating: [Int](), count: items.count)
    var down = Array(repeating: [Int](), count: items.count)
    for link in links {
      down[link.upper].append(link.lower)
      up[link.lower].append(link.upper)
    }
    var position = Array(repeating: 0.0, count: items.count)
    for layer in layers { for (p, i) in layer.enumerated() { position[i] = Double(p) } }
    let linksBySlot = Array(Dictionary(grouping: links, by: { items[$0.upper].slot }).values)
    func sort(_ s: Int, by neighbors: [[Int]]) {
      let keyed = layers[s].map { i -> (Int, Double) in
        let near = neighbors[i]
        return (i, near.isEmpty ? position[i] : near.map { position[$0] }.reduce(0, +) / Double(near.count))
      }
      // A stable sort keeps the current order of ties.
      layers[s] = keyed.enumerated().sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }.map(\.element.0)
      for (p, i) in layers[s].enumerated() { position[i] = Double(p) }
    }
    var best = layers
    var fewest = Self.crossings(linksBySlot, position: position)
    for pass in 0..<8 {
      if pass % 2 == 0 {
        for s in layers.indices.dropFirst() { sort(s, by: up) }
      } else {
        for s in layers.indices.reversed().dropFirst() { sort(s, by: down) }
      }
      let count = Self.crossings(linksBySlot, position: position)
      if count < fewest {
        fewest = count
        best = layers
      }
    }
    layers = best
  }

  /// The pairs of links that cross, for links grouped by the slot of their upper item.
  private static func crossings(_ linksBySlot: [[(upper: Int, lower: Int)]], position: [Double]) -> Int {
    var count = 0
    for links in linksBySlot {
      for (i, a) in links.enumerated() {
        for b in links[(i + 1)...]
        where (position[a.upper] - position[b.upper]) * (position[a.lower] - position[b.lower]) < 0 {
          count += 1
        }
      }
    }
    return count
  }

  /// Places each item across its slot near the average of its neighbors, keeping the slot's order and the gaps
  /// between items.
  mutating func placeAcross() {
    var neighbors = Array(repeating: [Int](), count: items.count)
    for link in links {
      neighbors[link.upper].append(link.lower)
      neighbors[link.lower].append(link.upper)
    }
    for layer in layers {
      var x: CGFloat = 0
      for i in layer {
        items[i].across = x + items[i].size.across / 2
        x += items[i].size.across + MermaidLayout.itemGap
      }
    }
    func pass(_ s: Int, toward: (Int) -> Bool) {
      let wanted = layers[s].map { i -> CGFloat in
        let near = neighbors[i].filter { toward(items[$0].slot) }
        guard !near.isEmpty else { return items[i].across }
        return near.map { items[$0].across }.reduce(0, +) / CGFloat(near.count)
      }
      place(layer: layers[s], wanted: wanted)
    }
    let slots = Array(layers.indices)
    for _ in 0..<4 {
      for s in slots.dropFirst() { pass(s) { $0 == s - 1 } }
      for s in slots.reversed().dropFirst() { pass(s) { $0 == s + 1 } }
    }
    for s in slots { pass(s) { $0 != s } }
    let left = items.map { $0.across - $0.size.across / 2 }.min() ?? 0
    for i in items.indices { items[i].across -= left }
  }

  /// Sets the centers of `layer`'s items as near `wanted` as the order and the gaps allow, by least squares.
  private mutating func place(layer: [Int], wanted: [CGFloat]) {
    guard !layer.isEmpty else { return }
    // Each item's offset is how far its center must sit past the first item's center. Subtracting the offsets
    // turns the gaps into an order constraint, which pooling adjacent violators solves.
    var offsets: [CGFloat] = [0]
    for (a, b) in zip(layer, layer.dropFirst()) {
      offsets.append(offsets.last! + (items[a].size.across + items[b].size.across) / 2 + MermaidLayout.itemGap)
    }
    var blocks: [(sum: CGFloat, count: CGFloat)] = []
    for (w, offset) in zip(wanted, offsets) {
      blocks.append((w - offset, 1))
      while blocks.count > 1,
        blocks[blocks.count - 2].sum / blocks[blocks.count - 2].count > blocks[blocks.count - 1].sum
          / blocks[blocks.count - 1].count
      {
        let last = blocks.removeLast()
        blocks[blocks.count - 1].sum += last.sum
        blocks[blocks.count - 1].count += last.count
      }
    }
    var k = 0
    for block in blocks {
      for _ in 0..<Int(block.count) {
        items[layer[k]].across = block.sum / block.count + offsets[k]
        k += 1
      }
    }
  }

  /// Gives each slot the depth of its deepest item, and centers each item in its slot.
  mutating func placeAlong() {
    var cursor: CGFloat = 0
    for (s, layer) in layers.enumerated() {
      let depth = layer.map { items[$0].size.along }.max() ?? 0
      if s > 0 { cursor += MermaidLayout.rankGap }
      for i in layer {
        items[i].along = cursor + depth / 2
        items[i].depth = depth
      }
      cursor += depth
    }
  }
}
