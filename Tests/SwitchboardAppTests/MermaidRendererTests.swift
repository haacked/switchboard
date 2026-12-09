import AppKit
import Foundation
import Testing
import WebKit

@testable import SwitchboardApp

/// The premultiplied RGBA pixels of an image, top row first.
private struct Pixels: Equatable {
  let width: Int
  let height: Int
  let bytes: [UInt8]

  init?(_ image: NSImage) {
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    width = cg.width
    height = cg.height
    var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
    let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
          bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
      return true
    }
    guard drawn else { return nil }
    self.bytes = bytes
  }

  func alpha(x: Int, y: Int) -> UInt8 { bytes[(y * width + x) * 4 + 3] }

  var hasAnOpaquePixel: Bool { stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] > 0 } }
}

/// A TCP socket on 127.0.0.1 that records whether anything connected to it.
private final class LoopbackListener {
  let port: Int
  private let fd: Int32

  init() throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
        bind(fd, pointer, length) == 0 && listen(fd, 16) == 0 && getsockname(fd, pointer, &length) == 0
      }
    }
    guard bound, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
      close(fd)
      throw CocoaError(.featureUnsupported)
    }
    self.fd = fd
    port = Int(UInt16(bigEndian: address.sin_port))
  }

  deinit { close(fd) }

  /// Whether a connection arrives within `wait`.
  func connects(within wait: Duration) async -> Bool {
    let end = ContinuousClock.now + wait
    repeat {
      let client = accept(fd, nil, nil)
      if client >= 0 {
        close(client)
        return true
      }
      try? await Task.sleep(for: .milliseconds(50))
    } while ContinuousClock.now < end
    return false
  }
}

/// What a render gave, or `.unfinished` when it had not ended by the deadline.
private enum Render {
  case image(NSImage)
  case noImage
  case unfinished

  var image: NSImage? { if case .image(let image) = self { image } else { nil } }
  var endedWithoutAnImage: Bool { if case .noImage = self { true } else { false } }
}

/// A render that starts at once. A test reads its result with a deadline and never waits on a render that hangs,
/// because a hung render would otherwise hold the whole test run past its time limit.
@MainActor private final class Rendering {
  private var outcome: Render?

  init(_ draw: @escaping @MainActor () async -> NSImage?) {
    Task { @MainActor in
      let image = await draw()
      self.outcome = image.map(Render.image) ?? .noImage
    }
  }

  func result(within limit: Duration = .seconds(30)) async -> Render {
    let end = ContinuousClock.now + limit
    while outcome == nil, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
    return outcome ?? .unfinished
  }
}

@MainActor @Suite(.timeLimit(.minutes(2))) struct MermaidRendererTests {
  private static let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
  private static let vendored = repoRoot.appendingPathComponent("assets/mermaid")

  /// The timeout leaves room for a cold start on a loaded machine. It stays under the 30 second deadline that
  /// `Rendering` gives a result.
  private func renderer() throws -> MermaidRenderer {
    let script: URL = try #require(MermaidRenderer.scriptURL(environment: [:]))
    return MermaidRenderer(script: script, timeout: .seconds(20))
  }

  private func draw(_ source: String, dark: Bool = false, with renderer: MermaidRenderer) async -> Render {
    await Rendering { await renderer.image(source, dark: dark) }.result()
  }

  private func temp() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  // MARK: - Finding the script

  @Test func withoutAnOverrideOrAnAppTheScriptComesFromTheSourceTree() throws {
    let found = try #require(MermaidRenderer.scriptURL(environment: [:]))

    #expect(
      found.resolvingSymlinksInPath().path
        == Self.vendored.appendingPathComponent("mermaid.min.js").resolvingSymlinksInPath().path)
  }

  @Test func theEnvironmentOverridesTheScript() throws {
    let folder = try temp()
    defer { try? FileManager.default.removeItem(at: folder) }
    let script = folder.appendingPathComponent("mermaid.min.js")
    try Data("/* test */".utf8).write(to: script)

    let found = MermaidRenderer.scriptURL(environment: ["SB_MERMAID_JS": script.path])

    #expect(found?.resolvingSymlinksInPath().path == script.resolvingSymlinksInPath().path)
  }

  @Test func anEmptyOverrideFallsBackToTheSourceTree() {
    #expect(
      MermaidRenderer.scriptURL(environment: ["SB_MERMAID_JS": ""])?.resolvingSymlinksInPath().path
        == Self.vendored.appendingPathComponent("mermaid.min.js").resolvingSymlinksInPath().path)
  }

  @Test func theAppBundlesScriptComesBeforeTheSourceTreeAndAfterTheOverride() throws {
    let folder = try temp()
    defer { try? FileManager.default.removeItem(at: folder) }
    let app = folder.appendingPathComponent("Fake.app")
    let mermaid = app.appendingPathComponent("Contents/Resources/Mermaid")
    try FileManager.default.createDirectory(at: mermaid, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    let plist = """
      <?xml version="1.0" encoding="UTF-8"?>
      <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>test.mermaid</string></dict></plist>
      """
    try plist.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
    let bundled = mermaid.appendingPathComponent("mermaid.min.js")
    try Data("/* bundled */".utf8).write(to: bundled)
    let override = folder.appendingPathComponent("override.js")
    try Data("/* override */".utf8).write(to: override)
    let bundle = try #require(Bundle(url: app))

    let fromBundle = MermaidRenderer.scriptURL(environment: [:], bundle: bundle)
    let fromOverride = MermaidRenderer.scriptURL(environment: ["SB_MERMAID_JS": override.path], bundle: bundle)

    #expect(fromBundle?.resolvingSymlinksInPath().path == bundled.resolvingSymlinksInPath().path)
    #expect(fromOverride?.resolvingSymlinksInPath().path == override.resolvingSymlinksInPath().path)
  }

  @Test func theVendoredScriptIsMermaid12_4_1UnderItsLicense() throws {
    let version = try String(contentsOf: Self.vendored.appendingPathComponent("VERSION"), encoding: .utf8)
    let license = try String(contentsOf: Self.vendored.appendingPathComponent("LICENSE"), encoding: .utf8)

    let script = try String(contentsOf: Self.vendored.appendingPathComponent("mermaid.min.js"), encoding: .utf8)

    #expect(version.trimmingCharacters(in: .whitespacesAndNewlines) == "12.4.1")
    #expect(license.contains("MIT License"))
    #expect(script.contains("\"12.4.1\""))
  }

  // MARK: - Rendering

  @Test(arguments: [MermaidFixtures.storage, MermaidFixtures.removal], [false, true])
  func eachTestDiagramRendersToAnImageWithATransparentCorner(source: String, dark: Bool) async throws {
    let renderer = try renderer()

    let image = try #require(await draw(source, dark: dark, with: renderer).image)

    let pixels = try #require(Pixels(image))
    #expect(pixels.width > 0 && pixels.height > 0)
    #expect(pixels.alpha(x: 0, y: 0) == 0)
    #expect(pixels.hasAnOpaquePixel)
  }

  @Test func theDarkAppearanceDrawsTheDiagramDifferently() async throws {
    let renderer = try renderer()

    let light = try #require(await draw(MermaidFixtures.removal, dark: false, with: renderer).image)
    let dark = try #require(await draw(MermaidFixtures.removal, dark: true, with: renderer).image)

    #expect(Pixels(light) != Pixels(dark))
  }

  @Test(arguments: [
    "sequenceDiagram\n  Alice->>Bob: hi\n  Bob-->>Alice: hello",
    "pie title Pets\n  \"Dogs\" : 3\n  \"Cats\" : 2",
    "classDiagram\n  Animal <|-- Duck",
    "stateDiagram-v2\n  [*] --> Still\n  Still --> [*]",
  ])
  func otherDiagramTypesRender(source: String) async throws {
    let renderer = try renderer()

    #expect(await draw(source, with: renderer).image != nil)
  }

  @Test(arguments: ["", "this is not a diagram", "flowchart LR\n  A -->", "sequenceDiagram\n  Alice->>: hi"])
  func sourceMermaidCannotParseGivesNil(source: String) async throws {
    let renderer = try renderer()

    #expect(await draw(source, with: renderer).endedWithoutAnImage)
  }

  @Test func aRenderAfterAFailedOneStillDraws() async throws {
    let renderer = try renderer()
    _ = await draw("this is not a diagram", with: renderer)

    #expect(await draw(MermaidFixtures.storage, with: renderer).image != nil)
  }

  @Test func aMissingScriptGivesNil() async throws {
    let renderer = MermaidRenderer(script: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)/mermaid.min.js"))

    #expect(await draw(MermaidFixtures.storage, with: renderer).endedWithoutAnImage)
  }

  @Test func aScriptThatIsNotMermaidGivesNil() async throws {
    let folder = try temp()
    defer { try? FileManager.default.removeItem(at: folder) }
    let script = folder.appendingPathComponent("mermaid.min.js")
    try Data("window.notMermaid = true;".utf8).write(to: script)
    let renderer = MermaidRenderer(script: script)

    #expect(await draw(MermaidFixtures.storage, with: renderer).endedWithoutAnImage)
  }

  /// One fake `render` waits on a promise that never settles, and the other never returns.
  @Test(arguments: [
    "window.mermaid = { initialize() {}, render() { return new Promise(() => {}); } };",
    "window.mermaid = { initialize() {}, render() { while (true) {} } };",
  ])
  func aRenderThatNeverEndsGivesNilAfterTheTimeout(script text: String) async throws {
    let folder = try temp()
    defer { try? FileManager.default.removeItem(at: folder) }
    let script = folder.appendingPathComponent("mermaid.min.js")
    try Data(text.utf8).write(to: script)
    let renderer = MermaidRenderer(script: script, timeout: .seconds(1))

    let result = await Rendering { await renderer.image(MermaidFixtures.storage, dark: false) }
      .result(within: .seconds(20))

    #expect(result.endedWithoutAnImage)
  }

  /// The fake `render` hangs on the source `hang` and draws a small square for any other source.
  @Test(arguments: ["new Promise(() => {})", "(() => { while (true) {} })()"])
  func aRenderAfterATimeoutStillDraws(hang: String) async throws {
    let folder = try temp()
    defer { try? FileManager.default.removeItem(at: folder) }
    let script = folder.appendingPathComponent("mermaid.min.js")
    let svg = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 10 10'><rect width='10' height='10'/></svg>"
    let text = """
      window.mermaid = { initialize() {}, render(id, source) {
        return source === 'hang' ? \(hang) : Promise.resolve({svg: "\(svg)"});
      } };
      """
    try Data(text.utf8).write(to: script)
    let renderer = MermaidRenderer(script: script, timeout: .seconds(10))

    #expect(await draw("hang", with: renderer).endedWithoutAnImage)
    #expect(await draw("draws", with: renderer).image != nil)
  }

  /// The diagram view shows the copy button only beside a drawn diagram. Both appearances render first, so the view
  /// finds a cached image in either one on its first layout. The shared renderer keeps its 5 second timeout, and a
  /// timeout is not cached, so a render that times out under load gets two more tries. No other test uses this
  /// source, so the shared cache does not change what another test sees.
  @Test func aMermaidFenceInMarkdownShowsTheDrawnDiagram() async throws {
    let source = "graph TD\n  RouteCheck --> Drawn"
    for dark in [false, true] {
      var image: NSImage?
      for _ in 0..<3 where image == nil {
        image = await Rendering { await MermaidRenderer.shared.image(source, dark: dark) }.result().image
      }
      _ = try #require(image)
    }

    let hosted = HostedView(MarkdownView(text: "```MERMAID\n\(source)\n```"))

    #expect(hosted.elements.filter { $0.label == "Mermaid diagram: \(source)" }.count == 1)
  }

  @Test func rendersStartedTogetherEachGiveTheirOwnDiagram() async throws {
    let alone = try renderer()
    let storageAlone = try #require(await draw(MermaidFixtures.storage, with: alone).image)
    let removalAlone = try #require(await draw(MermaidFixtures.removal, with: alone).image)
    let together = try renderer()

    let storage = Rendering { await together.image(MermaidFixtures.storage, dark: false) }
    let removal = Rendering { await together.image(MermaidFixtures.removal, dark: false) }
    let storageTogether = await storage.result().image
    let removalTogether = await removal.result().image

    #expect(storageTogether?.size == storageAlone.size)
    #expect(removalTogether?.size == removalAlone.size)
  }

  /// Each source asks the page for a resource on a local port. The page's content security policy must block all
  /// of them, so the diagram's text never leaves the machine. The listener accepts no data, so a load that gets
  /// through can also hang the render. A source that draws shows that Mermaid read it, so the policy is what stopped
  /// the load. Mermaid sizes an image shape from the loaded image, so that source draws nothing once the load fails.
  @Test(arguments: [
    ("flowchart LR\n  A@{ img: \"http://127.0.0.1:PORT/a.png\", label: \"A\", pos: \"t\", w: 60, h: 60 }", false),
    ("flowchart LR\n  A[\"<img src='http://127.0.0.1:PORT/a.png'>\"] --> B", true),
    ("flowchart LR\n  A --> B\n  click A href \"http://127.0.0.1:PORT/a\"", true),
  ])
  func aRenderLoadsNothingFromTheNetwork(template: String, draws: Bool) async throws {
    let control = try LoopbackListener()
    let plain = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
    plain.loadHTMLString("<img src='http://127.0.0.1:\(control.port)/c.png'>", baseURL: nil)
    try #require(
      await control.connects(within: .seconds(10)), "a page without the policy should reach the listener")
    let listener = try LoopbackListener()
    let source = template.replacingOccurrences(of: "PORT", with: "\(listener.port)")
    let renderer = try renderer()

    let drawn = await draw(source, with: renderer)

    if draws { #expect(drawn.image != nil) }
    #expect(await !listener.connects(within: .seconds(1)))
  }

  @Test func aGanttChartHasTheSameWidthAfterAnotherDiagram() async throws {
    let gantt = "gantt\n  dateFormat YYYY-MM-DD\n  section Release\n  Build :2026-12-08, 1d"
    let fresh = try renderer()
    let first = try #require(await draw(gantt, with: fresh).image)
    let renderer = try renderer()
    _ = try #require(await draw("flowchart TD\n  A", with: renderer).image)

    let after = try #require(await draw(gantt, with: renderer).image)

    #expect(after.size == first.size)
  }

  @Test func aSourceOverMermaidsTextLimitShowsItsSource() async throws {
    let source = "flowchart LR\n  A[" + String(repeating: "x", count: 50_001) + "]"

    let renderer = try renderer()

    #expect(await draw(source, with: renderer).endedWithoutAnImage)
  }

  @Test func aDiagramWithoutAViewBoxStillDraws() async throws {
    let renderer = try renderer()

    #expect(await draw("info", with: renderer).image != nil)
  }

  @Test func sourcesThatDifferOnlyInUnicodeComposition() async throws {
    let renderer = try renderer()
    let composed = try #require(await draw("sequenceDiagram\n  \u{C9}->>\u{C9}: hello", with: renderer).image)
    let decomposed = try #require(await draw("sequenceDiagram\n  \u{C9}->>E\u{301}: hello", with: renderer).image)

    #expect(composed.size != decomposed.size)
  }
}
