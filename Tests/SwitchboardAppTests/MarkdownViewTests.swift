import AppKit
import Foundation
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@Suite struct MarkdownViewTests {
  @Test func eachItemOfATopLevelListIsARowOfItsOwn() {
    let item = { (text: MarkdownText) in MarkdownBlock.Item(checked: nil, blocks: [.paragraph(text)]) }
    let rows = MarkdownView.rows(splitting: [
      .paragraph("intro"), .list(number: 3, items: [item("a"), item("b"), item("c")]), .rule,
    ])
    #expect(
      rows.map(\.block) == [
        .paragraph("intro"), .list(number: 3, items: [item("a")]), .list(number: 4, items: [item("b")]),
        .list(number: 5, items: [item("c")]), .rule,
      ])
    #expect(rows.map(\.gap) == [8, 8, 3, 3, 8])
  }

  @Test func eachAlertKindHasItsOwnIconAndColor() {
    let kinds = MarkdownBlock.AlertKind.allCases
    #expect(Set(kinds.map(\.icon)).count == kinds.count)
    #expect(Set(kinds.map(\.color)).count == kinds.count)
    for kind in kinds {
      #expect(NSImage(systemSymbolName: kind.icon, accessibilityDescription: nil) != nil, "\(kind.icon)")
    }
  }

  @Test func alertKindsKeepTheirIconsAndColors() {
    let kinds = MarkdownBlock.AlertKind.allCases
    #expect(kinds == [.note, .tip, .important, .warning, .caution])
    #expect(
      kinds.map(\.icon) == [
        "info.circle", "lightbulb", "exclamationmark.bubble", "exclamationmark.triangle", "exclamationmark.octagon",
      ])
    #expect(kinds.map(\.color) == [.blue, .green, .purple, .orange, .red])
  }

  @Test func tableAlignmentsKeepTheirEdges() {
    let alignments: [MarkdownBlock.Alignment] = [.leading, .center, .trailing]
    #expect(alignments.map(\.horizontal) == [.leading, .center, .trailing])
    #expect(alignments.map(\.text) == [.leading, .center, .trailing])
  }

  @Test func noImageLoadsWithoutAClick() {
    let sources = [
      "https://x.example/a.png", "file:///tmp/a.png", "file:///net/attacker.example/export/x.png",
      "file:///Users/me/Desktop/a.png", "file:///Users/me/Documents/a.png",
      "file:///Users/me/Downloads/a.png", "file:///Volumes/Share/a.png",
    ]
    for source in sources {
      #expect(!MarkdownImageLoader.loadsUnasked(URL(string: source)!), "\(source)")
    }
  }

  @Test func aLocalImageLoadsOnlyFromARegularFileUnderTheLimit() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let png = folder.appendingPathComponent("a.png")
    let image = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { _ in
      NSColor.red.setFill()
      NSBezierPath.fill(NSRect(x: 0, y: 0, width: 4, height: 4))
      return true
    }
    let tiff = try #require(image.tiffRepresentation)
    try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])).write(to: png)
    let fifo = folder.appendingPathComponent("fifo").path
    #expect(mkfifo(fifo, 0o600) == 0)
    let link = folder.appendingPathComponent("zero.png")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/dev/zero")

    #expect(await MarkdownImageLoader.load(png) != nil)
    #expect(await MarkdownImageLoader.load(png, limit: 16) == nil)
    #expect(await MarkdownImageLoader.load(URL(fileURLWithPath: "/dev/zero")) == nil)
    #expect(await MarkdownImageLoader.load(link) == nil)
    #expect(await MarkdownImageLoader.load(URL(fileURLWithPath: fifo)) == nil)
    #expect(await MarkdownImageLoader.load(folder.appendingPathComponent("missing.png")) == nil)
  }

  @MainActor @Test func aDiagramSpeaksEachEdgeWithItsLabelThenEachNodeWithoutEdges() throws {
    let diagram = try #require(
      MermaidDiagram.make(language: "Mermaid", source: "flowchart LR\n  A -->|go| B[b<br>c]\n  C"))

    #expect(diagram.spokenDescription == "Flowchart. A to b c, go. C")
  }

  @MainActor
  @Test(arguments: [
    ("A --> B", "A to B"), ("A <--- B", "B to A"), ("A <--> B", "A to and from B"), ("A --- B", "A linked with B"),
    ("A <-- no --- B", "B to A, no"), ("A -.-> B", "A to B"), ("A <==> B", "A to and from B"),
  ])
  func aDiagramSpeaksEachEdgeInTheDirectionOfItsArrow(edge: String, spoken: String) throws {
    let diagram = try #require(MermaidDiagram.make(language: "mermaid", source: "flowchart LR\n  \(edge)"))

    #expect(diagram.spokenDescription == "Flowchart. \(spoken)")
  }

  @MainActor @Test func anEdgesLineBendsAtEachPointOfItsRoute() {
    let corner = CGPoint(x: 100, y: 0)
    let line = MermaidDiagramView.line(through: [.zero, corner, CGPoint(x: 100, y: 100)])
    let drawn = line.strokedPath(StrokeStyle(lineWidth: 2))

    #expect(drawn.contains(CGPoint(x: 98, y: 2)))
    #expect(drawn.contains(CGPoint(x: 50, y: 0)) && drawn.contains(CGPoint(x: 100, y: 50)))
    #expect(!drawn.contains(CGPoint(x: 87.5, y: 12.5)))
    #expect(!drawn.contains(corner))
  }

  @MainActor @Test func anEdgesLineThroughShortSegmentsStaysBetweenItsPoints() {
    let points = [CGPoint.zero, CGPoint(x: 4, y: 0), CGPoint(x: 4, y: 6), CGPoint(x: 40, y: 6)]
    let bounds = MermaidDiagramView.line(through: points).boundingRect

    #expect(CGRect(x: 0, y: 0, width: 40, height: 6).insetBy(dx: -0.01, dy: -0.01).contains(bounds))
  }

  @MainActor @Test func anArrowheadOnASegmentShorterThanItselfKeepsItsSizeAndDirection() {
    let head = MermaidDiagramView.arrowhead(at: CGPoint(x: 10, y: 0), from: CGPoint(x: 7, y: 0), length: 8)

    #expect(head.boundingRect.insetBy(dx: -0.01, dy: -0.01).contains(CGRect(x: 2, y: -4.4, width: 8, height: 8.8)))
  }

  @MainActor @Test func onlyAMermaidCodeBlockMakesADiagram() {
    #expect(MermaidDiagram.make(language: "text", source: "flowchart LR\n  A --> B") == nil)
    #expect(MermaidDiagram.make(language: nil, source: "flowchart LR\n  A --> B") == nil)
  }
}
