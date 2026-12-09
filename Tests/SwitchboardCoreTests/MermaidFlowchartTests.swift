import Foundation
import Testing

@testable import SwitchboardCore

private func node(_ chart: Chart, _ id: String) -> Chart.Node? { chart.nodes.first { $0.id == id } }

/// Each edge as the IDs of its two nodes.
private func ends(_ chart: Chart) -> [[String]] {
  chart.edges.map { [chart.nodes[$0.from].id, chart.nodes[$0.to].id] }
}

private func rgb(_ red: UInt8, _ green: UInt8, _ blue: UInt8) -> Chart.Color {
  Chart.Color(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255)
}

/// A left-to-right chart with the given lines after its header.
private func leftToRight(_ body: String) -> Chart? { Chart.parse("flowchart LR\n" + body) }

@Suite struct MermaidFlowchartTests {
  // MARK: - the storage diagram (LR)

  @Test func theStorageDiagramReadsItsDirectionNodesAndEdges() throws {
    let chart = try #require(Chart.parse(MermaidFixtures.storage))

    #expect(chart.direction == .leftRight)
    #expect(chart.nodes.map(\.id) == ["Editor", "CH", "Insights", "Flags", "PG"])
    #expect(ends(chart) == [["Editor", "CH"], ["Insights", "CH"], ["Flags", "PG"]])
  }

  @Test func theStorageDiagramReadsLabelsAndShapes() throws {
    let chart = try #require(Chart.parse(MermaidFixtures.storage))

    #expect(node(chart, "Editor")?.label == "Cohort editor\npeople list")
    #expect(node(chart, "Editor")?.shape == .rectangle)
    #expect(node(chart, "CH")?.label == "ClickHouse")
    #expect(node(chart, "CH")?.shape == .cylinder)
    #expect(node(chart, "Insights")?.label == "Insights & queries")
    #expect(node(chart, "Flags")?.label == "Feature flags")
    #expect(node(chart, "PG")?.label == "Postgres")
    #expect(node(chart, "PG")?.shape == .cylinder)
  }

  @Test func theStorageDiagramResolvesClassesDefinedAfterTheirNodes() throws {
    let chart = try #require(Chart.parse(MermaidFixtures.storage))
    let yellow = Chart.Style(fill: rgb(0xf9, 0xbd, 0x2b), stroke: rgb(0xf9, 0xbd, 0x2b), text: rgb(0, 0, 0))
    let gray = Chart.Style(fill: rgb(0xe5, 0xe7, 0xeb), stroke: rgb(0xc7, 0xcc, 0xd1), text: rgb(0, 0, 0))

    for id in ["Editor", "Insights", "Flags"] { #expect(node(chart, id)?.style == yellow, "\(id)") }
    for id in ["CH", "PG"] { #expect(node(chart, id)?.style == gray, "\(id)") }
  }

  @Test func theStorageDiagramsEdgesAreSolidArrowsWithoutLabels() throws {
    let chart = try #require(Chart.parse(MermaidFixtures.storage))

    #expect(chart.edges.allSatisfy { $0.line == .solid && $0.arrowAtEnd && !$0.arrowAtStart && $0.label == nil })
  }

  // MARK: - the removal diagram (TD)

  @Test func theRemovalDiagramReadsItsDirectionNodesAndEdges() throws {
    let chart = try #require(Chart.parse(MermaidFixtures.removal))

    #expect(chart.direction == .topDown)
    #expect(chart.nodes.map(\.id) == ["A", "B", "R", "C", "D", "OK", "BAD"])
    #expect(ends(chart) == [["A", "B"], ["B", "R"], ["B", "C"], ["C", "D"], ["D", "OK"], ["D", "BAD"]])
    #expect(chart.edges.allSatisfy { $0.line == .solid && $0.arrowAtEnd && !$0.arrowAtStart })
  }

  @Test func theRemovalDiagramReadsEdgeLabelsThatHoldCommas() throws {
    let chart = try #require(Chart.parse(MermaidFixtures.removal))

    #expect(
      chart.edges.map(\.label) == [nil, "refused, busy", "accepted", nil, "succeeds", "fails after retries"])
  }

  @Test func theRemovalDiagramReadsLabelsWithPunctuationAndLineBreaks() throws {
    let chart = try #require(Chart.parse(MermaidFixtures.removal))

    #expect(node(chart, "A")?.label == "Click Remove")
    #expect(node(chart, "R")?.label == "503: try again in a few seconds\nnothing changed")
    #expect(node(chart, "C")?.label == "Mark the person as removed,\nso the background sync doesn't copy them back")
    #expect(node(chart, "OK")?.label == "Removed everywhere")
    #expect(node(chart, "BAD")?.label == "Gone from ClickHouse,\nstill in Postgres")
  }

  @Test func theRemovalDiagramReadsDiamondsAndRectangles() throws {
    let chart = try #require(Chart.parse(MermaidFixtures.removal))

    #expect(node(chart, "B")?.shape == .diamond)
    #expect(node(chart, "B")?.label == "ClickHouse delete")
    #expect(node(chart, "D")?.shape == .diamond)
    #expect(node(chart, "D")?.label == "Postgres delete")
    for id in ["A", "R", "C", "OK", "BAD"] { #expect(node(chart, id)?.shape == .rectangle, "\(id)") }
  }

  @Test func theRemovalDiagramResolvesEachClassAndLeavesUnclassedNodesUnstyled() throws {
    let chart = try #require(Chart.parse(MermaidFixtures.removal))
    let blue = Chart.Style(fill: rgb(0x1d, 0x4a, 0xff), stroke: rgb(0x1d, 0x4a, 0xff), text: rgb(0xff, 0xff, 0xff))
    let red = Chart.Style(fill: rgb(0xf5, 0x4e, 0x00), stroke: rgb(0xf5, 0x4e, 0x00), text: rgb(0xff, 0xff, 0xff))

    #expect(node(chart, "A")?.style.fill == rgb(0xf9, 0xbd, 0x2b))
    #expect(node(chart, "R")?.style == blue)
    #expect(node(chart, "OK")?.style == blue)
    #expect(node(chart, "BAD")?.style == red)
    for id in ["B", "C", "D"] { #expect(node(chart, id)?.style == Chart.Style(), "\(id)") }
  }

  // MARK: - headers

  @Test(arguments: [
    ("flowchart LR", Chart.Direction.leftRight), ("flowchart RL", .rightLeft), ("flowchart TD", .topDown),
    ("flowchart TB", .topDown), ("flowchart BT", .bottomUp), ("graph LR", .leftRight), ("graph TD", .topDown),
  ])
  func eachHeaderReadsItsDirection(header: String, direction: Chart.Direction) throws {
    let chart = try #require(Chart.parse(header + "\n  A --> B"))

    #expect(chart.direction == direction)
  }

  @Test func graphAndFlowchartHeadersReadTheSameChart() {
    let body = MermaidFixtures.removal.drop { $0 != "\n" }

    #expect(Chart.parse("graph TD" + body) == Chart.parse(MermaidFixtures.removal))
  }

  @Test func tbAndTdReadTheSameChart() {
    let body = MermaidFixtures.removal.drop { $0 != "\n" }

    #expect(Chart.parse("flowchart TB" + body) == Chart.parse(MermaidFixtures.removal))
  }

  @Test(arguments: [MermaidFixtures.storage, MermaidFixtures.removal])
  func windowsLineEndingsReadTheSameChart(source: String) throws {
    let crlf = source.replacingOccurrences(of: "\n", with: "\r\n")

    let chart = try #require(Chart.parse(crlf))

    #expect(chart == Chart.parse(source))
  }

  @Test func anIndentedHeaderReadsTheSameChart() {
    #expect(Chart.parse("  flowchart LR\n    A --> B") == Chart.parse("flowchart LR\n  A --> B"))
  }

  // MARK: - nodes

  @Test(arguments: [
    ("[", "]", Chart.Shape.rectangle), ("(", ")", .rounded), ("([", "])", .stadium), ("[(", ")]", .cylinder),
    ("{", "}", .diamond), ("((", "))", .circle), ("[[", "]]", .subroutine), ("{{", "}}", .hexagon),
  ])
  func eachShapeReadsItsLabelWithoutItsDelimiters(open: String, close: String, shape: Chart.Shape) throws {
    let asSource = try #require(leftToRight("  A\(open)x\(close) --> B"))
    let asTarget = try #require(leftToRight("  B --> A\(open)x\(close)"))
    let withClass = try #require(leftToRight("  A\(open)x\(close):::c --> B\n  classDef c fill:#000"))

    for parsed in [asSource, asTarget, withClass] {
      #expect(node(parsed, "A")?.shape == shape)
      #expect(node(parsed, "A")?.label == "x")
    }
    #expect(node(withClass, "A")?.style.fill == rgb(0, 0, 0))
  }

  @Test func aNodeWithoutALabelShowsItsIdInARectangle() throws {
    let chart = try #require(leftToRight("  A --> B"))

    #expect(node(chart, "A")?.label == "A")
    #expect(node(chart, "A")?.shape == .rectangle)
    #expect(node(chart, "B")?.label == "B")
  }

  @Test func aNodeReferencedAgainKeepsTheLabelAndShapeItWasDeclaredWith() throws {
    let chart = try #require(leftToRight("  A{Decide} --> B\n  B --> A\n  A --> C"))

    #expect(chart.nodes.map(\.id) == ["A", "B", "C"])
    #expect(node(chart, "A")?.label == "Decide")
    #expect(node(chart, "A")?.shape == .diamond)
  }

  @Test(arguments: ["<br>", "<br/>", "<br />"])
  func eachLineBreakTagSplitsALabel(tag: String) throws {
    let chart = try #require(leftToRight("  A[one\(tag)two\(tag)three] --> B"))

    #expect(node(chart, "A")?.label == "one\ntwo\nthree")
  }

  @Test(arguments: ["a, b", "ratio: 3", "this & that", "it's done", "a, b: c & d's"])
  func aLabelKeepsCommasColonsAmpersandsAndApostrophes(label: String) throws {
    let chart = try #require(leftToRight("  A[\(label)] --> B"))

    #expect(node(chart, "A")?.label == label)
  }

  @Test func aQuotedLabelKeepsBracketsAndArrows() throws {
    let chart = try #require(leftToRight(#"  A["Run [x] (y) {z} --> w"] --> B"#))

    #expect(node(chart, "A")?.label == "Run [x] (y) {z} --> w")
    #expect(ends(chart) == [["A", "B"]])
  }

  @Test(arguments: [
    ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("#quot;", "\""),
  ])
  func aLabelDecodesHTMLEntities(entity: String, character: String) throws {
    let chart = try #require(leftToRight("  A[x \(entity) y] --> B"))

    #expect(node(chart, "A")?.label == "x \(character) y")
  }

  // MARK: - edges

  @Test(arguments: [
    ("-->", Chart.Line.solid, true), ("---", .solid, false), ("-.->", .dotted, true), ("==>", .thick, true),
    ("===", .thick, false), ("-.-", .dotted, false),
  ])
  func eachLinkReadsItsLineAndArrow(link: String, line: Chart.Line, arrow: Bool) throws {
    let plain = try #require(leftToRight("  A \(link) B"))
    let labeled = try #require(leftToRight("  A \(link)|go| B"))

    for parsed in [plain, labeled] {
      #expect(ends(parsed) == [["A", "B"]])
      #expect(parsed.edges.first?.line == line)
      #expect(parsed.edges.first?.arrowAtEnd == arrow)
      #expect(parsed.edges.first?.arrowAtStart == false)
    }
    #expect(plain.edges.first?.label == nil)
    #expect(labeled.edges.first?.label == "go")
  }

  @Test func bothEdgeLabelFormsReadTheSameChart() throws {
    let text = try #require(leftToRight("  A -- refused, busy --> B"))

    #expect(leftToRight("  A -->|refused, busy| B") == text)
    #expect(text.edges.first?.label == "refused, busy")
    #expect(leftToRight("  A == go ==> B") == leftToRight("  A ==>|go| B"))
    #expect(leftToRight("  A -. go .-> B") == leftToRight("  A -.->|go| B"))
  }

  @Test(arguments: [
    (#"A -- "run --force" --> B"#, "A -->|run --force| B"), (#"A == "a == b" ==> B"#, "A ==>|a == b| B"),
    (#"A -. "x .- y" .-> B"#, "A -.->|x .- y| B"), (#"A --"quoted"--> B"#, "A -->|quoted| B"),
    ("A -- re-try --> B", "A -->|re-try| B"), ("A -- o text --> B", "A -->|o text| B"),
    ("A -- x --> B", "A -->|x| B"), ("A--text-->B", "A -->|text| B"), ("A -- text --- B", "A ---|text| B"),
    ("A <-- text --> B", "A <-->|text| B"), ("A -. text -.-> B", "A -.->|text| B"),
  ])
  func aLabelBeforeTheArrowReadsAsTheSameLabelInPipes(text: String, piped: String) throws {
    let chart = try #require(leftToRight(text))

    #expect(chart == leftToRight(piped))
    #expect(chart.edges.first?.label != nil)
  }

  @Test func aNodeWhoseIDStartsWithAnEndMarkNeedsASpaceAfterTheLink() throws {
    #expect(ends(try #require(leftToRight("A --- oB --> C"))) == [["A", "oB"], ["oB", "C"]])
    #expect(leftToRight("A---oB --> C") == nil)
  }

  @Test func aClassDefinitionReadsItsPropertyNamesInAnyCase() throws {
    let chart = try #require(leftToRight("  A:::k\n  classDef k FILL:#f00,Stroke:#00f"))

    #expect(node(chart, "A")?.style == Chart.Style(fill: rgb(255, 0, 0), stroke: rgb(0, 0, 255)))
  }

  @Test(arguments: [
    "classDef y fill:#f00", "class A,B hot", "subgraph one", "end", "style A fill:red", "A", "A --> B", "A[x]",
    "A:::hot", "A & B --> C", "A --o B", "A[/lean/]", "A@{ shape: rect }", "A; B", "  B -- go --> C",
    "; B --> C", "B o--o C", "B x== C", "B .-> C", "B<-->C", "B ~~~ C", "B -.-> C", "B==>C", "v1.-rc1 --> release",
    "B -. retry .-> C", "B -. retry .- C", "B <-. retry .-> C", "B -- go", "B <== go ==> C", "B x-- go --x C",
  ])
  func aLineThatStartsAsAStatementStartsDoes(line: String) {
    #expect(Chart.startsStatement(line))
  }

  @Test(arguments: [
    "That is all.", "Done.", "Note: see above", "", "- item", "A, B and C", "2 nodes", "# Title",
    "See [the docs](https://example.com) for details.", "See (the docs) for details.", "Total = 5", "Step - do this",
    "Less < more", "About ~5 nodes",
  ])
  func aLineOfProseDoesNotStartAStatement(line: String) {
    #expect(!Chart.startsStatement(line))
  }

  @Test func anArrowAtBothEndsReadsBothArrows() throws {
    let edge = try #require(leftToRight("  A <--> B")?.edges.first)

    #expect(edge.arrowAtStart && edge.arrowAtEnd)
  }

  @Test(arguments: [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("#quot;", "\"")])
  func anEdgeLabelDecodesHTMLEntitiesInBothForms(entity: String, character: String) throws {
    let text = try #require(leftToRight("  A -- a \(entity) b --> B"))
    let pipe = try #require(leftToRight("  A -->|a \(entity) b| B"))

    #expect(text == pipe)
    #expect(text.edges.first?.label == "a \(character) b")
  }

  @Test func repeatedEdgesStaySeparate() throws {
    let chart = try #require(leftToRight("  A --> B\n  A --> B"))

    #expect(chart.edges.count == 2)
  }

  @Test func aGroupLinksEachPairAndAChainLinksEachStep() throws {
    let group = try #require(leftToRight("  A & B --> C & D"))
    let chain = try #require(leftToRight("  A --> B --> C"))

    #expect(ends(group) == [["A", "C"], ["A", "D"], ["B", "C"], ["B", "D"]])
    #expect(ends(chain) == [["A", "B"], ["B", "C"]])
  }

  @Test func statementsSplitBySemicolonsReadAsSeparateLines() {
    #expect(leftToRight("  A --> B; B --> C") == leftToRight("  A --> B\n  B --> C"))
    #expect(Chart.parse("graph TD; A --> B") == Chart.parse("graph TD\n  A --> B"))
  }

  @Test func aLaterMentionWithAShapeReplacesTheShapeAndLabel() throws {
    let chart = try #require(leftToRight("  A --> B\n  A{Decide} --> C"))

    #expect(node(chart, "A")?.shape == .diamond)
    #expect(node(chart, "A")?.label == "Decide")
  }

  @Test func theDefaultClassStylesEveryNode() throws {
    let chart = try #require(leftToRight("  A --> B\n  classDef default fill:#000"))

    for id in ["A", "B"] { #expect(node(chart, id)?.style.fill == rgb(0, 0, 0), "\(id)") }
  }

  // MARK: - classes

  @Test func aClassDefinedBeforeItsNodesResolvesAsOneDefinedAfter() throws {
    let definition = "  classDef y fill:#f9bd2b,stroke:#f9bd2b,color:#000;"
    let before = try #require(leftToRight(definition + "\n  A[a]:::y --> B"))
    let after = try #require(leftToRight("  A[a]:::y --> B\n" + definition))

    #expect(node(before, "A")?.style == node(after, "A")?.style)
    #expect(node(before, "A")?.style.fill == rgb(0xf9, 0xbd, 0x2b))
  }

  @Test func threeDigitAndSixDigitColorsReadTheSame() throws {
    let short = try #require(leftToRight("  A[a]:::k --> B\n  classDef k fill:#fff,stroke:#000,color:#1af;"))
    let long = try #require(leftToRight("  A[a]:::k --> B\n  classDef k fill:#ffffff,stroke:#000000,color:#11aaff;"))

    #expect(node(short, "A")?.style == node(long, "A")?.style)
    #expect(
      node(short, "A")?.style
        == Chart.Style(fill: rgb(0xff, 0xff, 0xff), stroke: rgb(0, 0, 0), text: rgb(0x11, 0xaa, 0xff)))
  }

  @Test func upperCaseHexReadsAsLowerCase() throws {
    let upper = try #require(leftToRight("  A[a]:::k --> B\n  classDef k fill:#F9BD2B"))

    #expect(node(upper, "A")?.style.fill == rgb(0xf9, 0xbd, 0x2b))
  }

  @Test func aClassDefinitionWithoutATrailingSemicolonReads() throws {
    let chart = try #require(leftToRight("  A[a]:::k --> B\n  classDef k fill:#000,stroke:#fff,color:#fff"))

    #expect(
      node(chart, "A")?.style == Chart.Style(fill: rgb(0, 0, 0), stroke: rgb(255, 255, 255), text: rgb(255, 255, 255)))
  }

  @Test func aClassDefinitionMaySetOnlySomeColors() throws {
    let chart = try #require(leftToRight("  A[a]:::k --> B\n  classDef k fill:#000;"))

    #expect(node(chart, "A")?.style == Chart.Style(fill: rgb(0, 0, 0)))
  }

  @Test(arguments: ["class A,B hot;", "class A,B hot", "class A hot\n  class B hot"])
  func aClassStatementAssignsAClassToEachNodeItNames(statement: String) throws {
    let chart = try #require(leftToRight("  A --> B\n  B --> C\n  \(statement)\n  classDef hot fill:#f54e00;"))

    #expect(node(chart, "A")?.style.fill == rgb(0xf5, 0x4e, 0x00))
    #expect(node(chart, "B")?.style.fill == rgb(0xf5, 0x4e, 0x00))
    #expect(node(chart, "C")?.style == Chart.Style())
  }

  @Test func aClassWithNoDefinitionLeavesItsNodeUnstyled() throws {
    let chart = try #require(leftToRight("  A[a]:::nowhere --> B"))

    #expect(node(chart, "A")?.style == Chart.Style())
  }

  // MARK: - comments and blank lines

  @Test func commentAndBlankLinesAreSkipped() {
    let commented =
      "flowchart LR\n  %% the first edge\n  A --> B\n\n  %% subgraph in a comment is still a comment\n  B --> C"

    #expect(Chart.parse(commented) == Chart.parse("flowchart LR\n  A --> B\n  B --> C"))
  }

  // MARK: - fallbacks

  @Test(arguments: ["", " ", "\n\n", "  \n\t\n"])
  func emptyInputReadsNoChart(source: String) {
    #expect(Chart.parse(source) == nil)
  }

  @Test(arguments: [
    "hello world",
    "A --> B",
    "flowchart XY\n  A --> B",
    "flowchartLR\n  A --> B",
    "flowchart LR\n  this is not mermaid",
    "flowchart LR\n  A[unclosed --> B",
    "flowchart LR\n  A(unclosed --> B",
    "flowchart LR\n  A{unclosed --> B",
    "flowchart LR\n  A -->",
    "flowchart LR\n  --> B",
    "flowchart LR\n  A -- no arrow B",
    "flowchart LR\n  A -->|unclosed B",
    "{\"json\": true}",
  ])
  func garbageReadsNoChart(source: String) {
    #expect(Chart.parse(source) == nil)
  }

  @Test(arguments: [
    "sequenceDiagram\n  Alice->>Bob: hi",
    "classDiagram\n  Animal <|-- Duck",
    "stateDiagram-v2\n  [*] --> Still",
    "erDiagram\n  CUSTOMER ||--o{ ORDER : places",
    "gantt\n  title A plan",
    "pie\n  \"Dogs\" : 386",
    "journey\n  title My day",
    "gitGraph\n  commit",
    "mindmap\n  root",
  ])
  func otherDiagramTypesReadNoChart(source: String) {
    #expect(Chart.parse(source) == nil)
  }

  /// Each statement follows a diagram that reads, so the statement alone is what makes the parse fail.
  @Test(arguments: [
    "subgraph one\n    A --> B\n  end",
    "subgraph one [Title]\n    X --> Y\n  end",
    "end",
    "style Editor fill:#f9f,stroke:#333",
    "click Editor callback",
    #"click Editor "https://example.com" "Tooltip""#,
    "linkStyle 0 stroke:#ff3,stroke-width:4px",
    "linkStyle default stroke:#ff3",
    "direction TB",
    "Editor --o CH",
    "Editor --x CH",
    "Editor o--o CH",
    "Editor ~~~ CH",
    "Flag>asymmetric] --> CH",
    "Lean[/parallelogram/] --> CH",
    "Back[\\parallelogram\\] --> CH",
    "Trap[/trapezoid\\] --> CH",
    "Dbl(((double))) --> CH",
    "accTitle: A title",
    "Editor@{ shape: rect }",
    "Editor --o CH --> PG",
    "Editor --x CH --> PG",
    "Editor --okay--> PG",
    "Editor ==o CH ==> PG",
    "Editor -- text --o CH --> PG",
    "Editor -- text --x CH --> PG",
    "Editor == text ==o CH ==> PG",
    "classDef bad fill:red",
    "classDef bad stroke:rgb(1,2,3)",
    "classDef bad color:#ff00",
    "classDef bad fill:#f00,color:white",
    "Editor ---> CH",
    "Editor ----> CH",
    "Editor ---- CH",
    "Editor ===> CH",
    "Editor ==== CH",
    "Editor -..-> CH",
    "Editor -..- CH",
    "Editor -- far ---> CH",
    "Editor == far ===> CH",
    "Editor -. far ..-> CH",
    #"%%{init: {"theme":"dark"}}%%"#,
    "%%{ init: { 'flowchart': { 'curve': 'linear' } } }%%",
    "MD[\"`**Required**`\"]",
    "MD(\"`*x*`\") --> CH",
    "Editor -- \"`**x**`\" --> CH",
    "Editor -->|\"`**x**`\"| CH",
    "Editor---oCH-->PG",
    "Editor---xCH",
    "Editor===oCH",
    "Editor-.-oCH",
    "Editor -- box--> CH",
    "Editor -- a -- b --> CH",
    "Editor -- run --force --> CH",
    "Editor -- --> CH",
    "Editor -- say \"hi\" --> CH",
    "Editor -- \"a\" b --> CH",
    "v1.-rc1 --> PG",
    "Editor --> v1.-rc1",
    "Editor:::y.-CH",
    "Editor.->CH",
    "MD[ \"`**Required**`\" ]",
    "Q[say \"hi\"]",
    "classDef bad FILL:red",
    "classDef bad Stroke:blue",
    "classDef bad fill:",
    "classDef bad fill:#+12345",
    "classDef bad color:#-fff",
  ])
  func anUnsupportedStatementMakesTheWholeChartFallBack(statement: String) throws {
    try #require(Chart.parse(MermaidFixtures.storage) != nil)

    #expect(Chart.parse(MermaidFixtures.storage + "\n  " + statement) == nil)
  }

  // MARK: - the size cap

  /// The given number of nodes in pairs, each pair joined by one edge.
  private func pairs(nodes count: Int) -> String {
    let lines = stride(from: 0, to: count, by: 2).map { i in
      i + 1 < count ? "  N\(i) --> N\(i + 1)" : "  N\(i) --> N0"
    }
    return "flowchart LR\n" + lines.joined(separator: "\n")
  }

  @Test func aChartAtTheNodeCapReadsAndOnePastItFallsBack() throws {
    try #require(Chart.maxEdges >= (Chart.maxNodes + 2) / 2)

    #expect(Chart.parse(pairs(nodes: Chart.maxNodes))?.nodes.count == Chart.maxNodes)
    #expect(Chart.parse(pairs(nodes: Chart.maxNodes + 1)) == nil)
  }

  @Test func aChartAtTheEdgeCapReadsAndOnePastItFallsBack() {
    func repeated(_ count: Int) -> String {
      "flowchart LR\n" + Array(repeating: "  A --> B", count: count).joined(separator: "\n")
    }

    #expect(Chart.parse(repeated(Chart.maxEdges))?.edges.count == Chart.maxEdges)
    #expect(Chart.parse(repeated(Chart.maxEdges + 1)) == nil)
  }

  @Test func aHugeInputFallsBackQuickly() {
    let source = "flowchart LR\n" + (0..<100_000).map { "  N\($0) --> N\($0 + 1)" }.joined(separator: "\n")
    let start = Date()

    #expect(Chart.parse(source) == nil)
    #expect(Date().timeIntervalSince(start) < 5)
  }

  @Test func oneGroupStatementAtTheEdgeCapReadsAndOnePastItFallsBack() {
    func statement(_ left: Int, _ right: Int) -> String {
      func group(_ count: Int) -> String { Array(repeating: "a", count: count).joined(separator: " & ") }
      return "flowchart LR\n  " + group(left) + " --> " + group(right)
    }
    let right = Chart.maxEdges / 10

    #expect(Chart.parse(statement(10, right))?.edges.count == 10 * right)
    #expect(Chart.parse(statement(11, right)) == nil)
  }

  @Test(arguments: [String(repeating: ".", count: 8_000) + " B", String(repeating: " ", count: 2_000) + "B"])
  func oneLongUnclosedLinkFallsBackQuickly(tail: String) {
    let start = Date()

    #expect(Chart.parse("flowchart LR\n  A --" + tail) == nil)
    #expect(Date().timeIntervalSince(start) < 1)
  }

  // MARK: - syntax next to the subset

  @Test(arguments: ["---", "-->", "-.->", "==>", " --- "])
  func aClassSuffixEndsWhereALinkStarts(link: String) throws {
    let chart = try #require(leftToRight("  A:::hot\(link)B\n  classDef hot fill:#f00"))

    #expect(ends(chart) == [["A", "B"]])
    #expect(node(chart, "A")?.style.fill == rgb(255, 0, 0))
  }

  @Test func aClassNameMayHoldAHyphen() throws {
    let chart = try #require(leftToRight("  A:::my-class-->B\n  classDef my-class fill:#f00"))

    #expect(ends(chart) == [["A", "B"]])
    #expect(node(chart, "A")?.style.fill == rgb(255, 0, 0))
  }

  @Test func aDirectiveBeforeTheHeaderMakesTheChartFallBack() {
    #expect(Chart.parse("%%{init: {\"theme\":\"dark\"}}%%\nflowchart LR\n  A --> B") == nil)
    #expect(Chart.parse("%% a comment\nflowchart LR\n  A --> B") != nil)
  }

  @Test func aLaterClassDefinitionAddsToAnEarlierOne() throws {
    let chart = try #require(leftToRight("  A:::k\n  classDef k fill:#f00\n  classDef k stroke:#00f"))

    #expect(node(chart, "A")?.style == Chart.Style(fill: rgb(255, 0, 0), stroke: rgb(0, 0, 255)))
  }

  @Test func aLaterClassDefinitionReplacesAColorItSetsAgain() throws {
    let chart = try #require(leftToRight("  A:::k\n  classDef k fill:#f00,stroke:#0f0\n  classDef k fill:#00f"))

    #expect(node(chart, "A")?.style == Chart.Style(fill: rgb(0, 0, 255), stroke: rgb(0, 255, 0)))
  }

  @Test func aClassDefinitionMayHoldPropertiesThatAreNotColors() throws {
    let chart = try #require(leftToRight("  A:::k\n  classDef k fill:#f00,stroke-width:2px,font-weight:bold"))

    #expect(node(chart, "A")?.style == Chart.Style(fill: rgb(255, 0, 0)))
  }
}
